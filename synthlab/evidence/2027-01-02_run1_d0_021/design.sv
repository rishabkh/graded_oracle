module psum_normalizer_divider #(
    parameter integer DATA_W = 64,
    parameter integer DEPTH = 32
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    input  wire [DATA_W-1:0]     i_dividend,
    input  wire [DATA_W-1:0]     i_divisor,
    input  wire                  i_window_open,
    input  wire                  i_window_close,
    output wire                  o_valid,
    output wire [DATA_W-1:0]     o_quotient,
    output wire [DATA_W-1:0]     o_remainder
);
    // DATA_W must be a positive multiple of DEPTH.
    // i_ce is a global clock enable, not a ready/valid handshake.
    // Inputs and outputs count as transfers only on enabled edges.
    // Latency and watchdog budgets are measured in enabled cycles.
    localparam integer DIGITS = DATA_W / DEPTH;
    localparam [63:0] PIPE_CYCLES = DEPTH;

    reg [DATA_W-1:0] partial_rem [0:DEPTH-1];
    reg [DATA_W-1:0] divisor     [0:DEPTH-1];
    reg [DATA_W-1:0] quotient    [0:DEPTH-1];
    reg [63:0]       token_id    [0:DEPTH-1];
    reg [DEPTH-1:0]  pipe_valid;
    reg [63:0]       issue_id;

    reg              window;
    reg              pv;
    reg              watch_pending;
    reg [63:0]       watch_age;
    reg [63:0]       deadline;
    reg [63:0]       watch_id;

    // Perform DIGITS restoring-division recurrence steps. The carry
    // bit avoids requiring a wider partial-remainder data register.
    function automatic [2*DATA_W-1:0] divide_slice;
        input [DATA_W-1:0] old_rem;
        input [DATA_W-1:0] den;
        input [DATA_W-1:0] old_quotient;
        reg [DATA_W-1:0] rr;
        reg [DATA_W-1:0] qq;
        reg [DATA_W-1:0] trial;
        reg carry;
        integer bit_step;
        begin
            rr = old_rem;
            qq = old_quotient;
            trial = {DATA_W{1'b0}};
            carry = 1'b0;
            for (bit_step = 0; bit_step < DIGITS; bit_step = bit_step + 1) begin
                carry = rr[DATA_W-1];
                trial = {rr[DATA_W-2:0], qq[DATA_W-1]};
                qq = {qq[DATA_W-2:0], 1'b0};
                if (carry || (trial >= den)) begin
                    rr = trial - den;
                    qq[0] = 1'b1;
                end else begin
                    rr = trial;
                end
            end
            divide_slice = {rr, qq};
        end
    endfunction

    assign o_valid = pipe_valid[DEPTH-1];
    assign o_quotient = quotient[DEPTH-1];
    assign o_remainder = partial_rem[DEPTH-1];

    wire watch_done;
    assign watch_done = pipe_valid[DEPTH-1] &&
                        (token_id[DEPTH-1] == watch_id);

    // Find the oldest token in the NEXT pipeline contents. On each
    // retirement the watchdog immediately adopts the next-oldest token,
    // using its existing pipeline age rather than restarting its budget.
    reg scan_found;
    reg [63:0] scan_age;
    reg [63:0] scan_id;
    integer s;
    always @(*) begin
        scan_found = 1'b0;
        scan_age = PIPE_CYCLES;
        scan_id = 64'd0;
        for (s = 0; s < DEPTH; s = s + 1) begin
            if (s == 0) begin
                if (i_valid) begin
                    scan_found = 1'b1;
                    scan_age = 64'd0;
                    scan_id = issue_id;
                end
            end else begin
                if (pipe_valid[s-1]) begin
                    scan_found = 1'b1;
                    scan_age = 64'(s);
                    scan_id = token_id[s-1];
                end
            end
        end
    end

    reg watch_pending_next;
    reg [63:0] watch_age_next;
    reg [63:0] deadline_next;
    reg [63:0] watch_id_next;
    always @(*) begin
        watch_pending_next = watch_pending;
        watch_age_next = watch_age;
        deadline_next = deadline;
        watch_id_next = watch_id;
        if (i_ce) begin
            if (!watch_pending || watch_done) begin
                watch_pending_next = scan_found;
                watch_age_next = scan_age;
                watch_id_next = scan_id;
                if (scan_found)
                    deadline_next = PIPE_CYCLES - scan_age;
                else
                    deadline_next = 64'd0;
            end else begin
                if (watch_age < PIPE_CYCLES)
                    watch_age_next = watch_age + 64'd1;
                if (deadline != 64'd0)
                    deadline_next = deadline - 64'd1;
            end
        end
    end

    integer init_stage;
    initial begin
        pipe_valid = {DEPTH{1'b0}};
        issue_id = 64'd0;
        window = 1'b0;
        pv = 1'b0;
        watch_pending = 1'b0;
        watch_age = PIPE_CYCLES;
        deadline = 64'd0;
        watch_id = 64'd0;
        for (init_stage = 0; init_stage < DEPTH; init_stage = init_stage + 1) begin
            partial_rem[init_stage] = {DATA_W{1'b0}};
            divisor[init_stage] = {DATA_W{1'b0}};
            quotient[init_stage] = {DATA_W{1'b0}};
            token_id[init_stage] = 64'd0;
        end
    end

    integer stage;
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            if (i_window_close)
                window <= 1'b0;
            else if (i_window_open)
                window <= 1'b1;

            pipe_valid[0] <= i_valid;
            divisor[0] <= i_divisor;
            token_id[0] <= issue_id;
            {partial_rem[0], quotient[0]} <=
                divide_slice({DATA_W{1'b0}}, i_divisor, i_dividend);
            if (i_valid)
                issue_id <= issue_id + 64'd1;

            for (stage = 1; stage < DEPTH; stage = stage + 1) begin
                pipe_valid[stage] <= pipe_valid[stage-1];
                divisor[stage] <= divisor[stage-1];
                token_id[stage] <= token_id[stage-1];
                {partial_rem[stage], quotient[stage]} <=
                    divide_slice(partial_rem[stage-1],
                                 divisor[stage-1], quotient[stage-1]);
            end

            watch_pending <= watch_pending_next;
            watch_age <= watch_age_next;
            deadline <= deadline_next;
            watch_id <= watch_id_next;
        end
    end

    // Previous-cycle bounded response: taking the last countdown tick
    // while a request is outstanding requires that request's completion.
    // The latched window can be opened and closed repeatedly.
    always @(posedge clk) begin
        if (pv && $past(window) && $past(watch_pending) &&
            $past(i_ce) && ($past(deadline) == 64'd1))
            assert ($past(watch_done));
    end
endmodule
