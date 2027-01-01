module psum_normalizer_divider #(
    parameter integer DATA_W = 64,
    parameter integer DEPTH = 32,
    parameter integer SNAP_DEPTH = 5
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
    output wire [DATA_W-1:0]     o_remainder,
    output wire                  o_snapshot_ready,
    output wire                  o_snapshot_valid,
    output wire                  o_snapshot_has_token,
    output wire [63:0]           o_snapshot_watch_id,
    output wire [63:0]           o_snapshot_token_id,
    output wire [DATA_W-1:0]     o_snapshot_quotient,
    output wire [DATA_W-1:0]     o_snapshot_remainder,
    output wire [DATA_W-1:0]     o_snapshot_divisor,
    output wire [((DEPTH > 1) ? $clog2(DEPTH) : 1)-1:0] o_snapshot_stage,
    output wire [SNAP_DEPTH-1:0] o_snapshot_slots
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

    localparam integer SNAP_AW = (SNAP_DEPTH > 1) ? $clog2(SNAP_DEPTH) : 1;
    localparam integer SNAP_CW = $clog2(SNAP_DEPTH + 1);
    localparam integer TAP_AW = (DEPTH > 1) ? $clog2(DEPTH) : 1;

    reg [SNAP_AW:0] snap_rptr;
    reg [SNAP_AW:0] snap_wptr;
    reg [DATA_W-1:0] snap_quotient [0:SNAP_DEPTH-1];
    reg [DATA_W-1:0] snap_remainder [0:SNAP_DEPTH-1];
    reg [DATA_W-1:0] snap_divisor [0:SNAP_DEPTH-1];
    reg [63:0] snap_token [0:SNAP_DEPTH-1];
    reg [63:0] snap_watch [0:SNAP_DEPTH-1];
    reg [TAP_AW-1:0] snap_stage [0:SNAP_DEPTH-1];
    reg [SNAP_DEPTH-1:0] snap_has;
    reg [SNAP_DEPTH-1:0] snap_live;

    reg sample_v;
    reg sample_has;
    reg sample_bypass;
    reg [TAP_AW-1:0] sample_pos;
    reg [63:0] sample_watch;
    reg [63:0] sample_token;
    reg [DATA_W-1:0] sample_quotient;
    reg [DATA_W-1:0] sample_remainder;
    reg [DATA_W-1:0] sample_divisor;
    reg emit_phase;

    wire snap_empty;
    wire snap_full;
    wire snap_pop;
    wire snap_take;
    wire [SNAP_AW-1:0] snap_raddr;
    wire [SNAP_AW-1:0] snap_waddr;
    wire [SNAP_CW-1:0] snap_used;
    wire [SNAP_CW-1:0] snap_held;

    function automatic [SNAP_AW:0] snap_advance;
        input [SNAP_AW:0] ptr;
        begin
            if (ptr[SNAP_AW-1:0] == SNAP_DEPTH - 1)
                snap_advance = {!ptr[SNAP_AW], {SNAP_AW{1'b0}}};
            else
                snap_advance = ptr + 1'b1;
        end
    endfunction

    assign snap_raddr = snap_rptr[SNAP_AW-1:0];
    assign snap_waddr = snap_wptr[SNAP_AW-1:0];
    assign snap_empty = (snap_rptr == snap_wptr);
    assign snap_full = (snap_raddr == snap_waddr) &&
                       (snap_rptr[SNAP_AW] != snap_wptr[SNAP_AW]);
    assign snap_used = (snap_rptr[SNAP_AW] == snap_wptr[SNAP_AW]) ?
                       (snap_waddr - snap_raddr) :
                       (SNAP_DEPTH + snap_waddr - snap_raddr);
    assign snap_held = snap_used + sample_v;
    assign snap_pop = i_ce && emit_phase && !snap_empty;
    // The pending pipeline read owns a FIFO slot before it completes.
    assign o_snapshot_ready = i_ce &&
        (snap_pop || (!snap_full && (snap_held < SNAP_DEPTH)));
    assign snap_take = i_ce && i_window_close && o_snapshot_ready;
    assign o_snapshot_valid = emit_phase && !snap_empty;
    assign o_snapshot_has_token = !snap_empty && snap_has[snap_raddr];
    assign o_snapshot_watch_id = snap_watch[snap_raddr];
    assign o_snapshot_token_id = snap_token[snap_raddr];
    assign o_snapshot_quotient = snap_quotient[snap_raddr];
    assign o_snapshot_remainder = snap_remainder[snap_raddr];
    assign o_snapshot_divisor = snap_divisor[snap_raddr];
    assign o_snapshot_stage = snap_stage[snap_raddr];
    assign o_snapshot_slots = snap_live;

    integer snap_slot;
    always @(*) begin
        for (snap_slot = 0; snap_slot < SNAP_DEPTH; snap_slot = snap_slot + 1) begin
            if (snap_rptr[SNAP_AW] == snap_wptr[SNAP_AW])
                snap_live[snap_slot] = (snap_slot >= snap_raddr) &&
                                       (snap_slot < snap_waddr);
            else
                snap_live[snap_slot] = (snap_slot >= snap_raddr) ||
                                       (snap_slot < snap_waddr);
        end
    end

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
    integer init_snapshot;
    initial begin
        pipe_valid = {DEPTH{1'b0}};
        issue_id = 64'd0;
        window = 1'b0;
        pv = 1'b0;
        watch_pending = 1'b0;
        watch_age = PIPE_CYCLES;
        deadline = 64'd0;
        watch_id = 64'd0;
        snap_rptr = {(SNAP_AW+1){1'b0}};
        snap_wptr = {(SNAP_AW+1){1'b0}};
        snap_has = {SNAP_DEPTH{1'b0}};
        sample_v = 1'b0;
        sample_has = 1'b0;
        sample_bypass = 1'b0;
        sample_pos = {TAP_AW{1'b0}};
        sample_watch = 64'd0;
        sample_token = 64'd0;
        sample_quotient = {DATA_W{1'b0}};
        sample_remainder = {DATA_W{1'b0}};
        sample_divisor = {DATA_W{1'b0}};
        emit_phase = 1'b0;
        for (init_snapshot = 0; init_snapshot < SNAP_DEPTH; init_snapshot = init_snapshot + 1) begin
            snap_quotient[init_snapshot] = {DATA_W{1'b0}};
            snap_remainder[init_snapshot] = {DATA_W{1'b0}};
            snap_divisor[init_snapshot] = {DATA_W{1'b0}};
            snap_token[init_snapshot] = 64'd0;
            snap_watch[init_snapshot] = 64'd0;
            snap_stage[init_snapshot] = {TAP_AW{1'b0}};
        end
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
            if (snap_take)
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

    always @(posedge clk) begin
        if (i_ce) begin
            emit_phase <= !emit_phase;
            sample_v <= snap_take;
            if (snap_take) begin
                sample_has <= watch_pending && (watch_age < PIPE_CYCLES);
                sample_bypass <= !watch_pending || (watch_age >= PIPE_CYCLES - 64'd1);
                sample_pos <= (watch_age < PIPE_CYCLES - 64'd1) ?
                              TAP_AW'(watch_age + 64'd1) : {TAP_AW{1'b0}};
                sample_watch <= watch_id;
                sample_token <= token_id[DEPTH-1];
                sample_quotient <= quotient[DEPTH-1];
                sample_remainder <= partial_rem[DEPTH-1];
                sample_divisor <= divisor[DEPTH-1];
            end
            if (sample_v) begin
                snap_wptr <= snap_advance(snap_wptr);
                snap_has[snap_waddr] <= sample_has;
                snap_watch[snap_waddr] <= sample_watch;
                snap_stage[snap_waddr] <= !sample_has ? {TAP_AW{1'b0}} :
                    (sample_bypass ? TAP_AW'(DEPTH-1) : sample_pos);
                snap_token[snap_waddr] <= !sample_has ? 64'd0 :
                    (sample_bypass ? sample_token : token_id[sample_pos]);
                snap_quotient[snap_waddr] <= !sample_has ? {DATA_W{1'b0}} :
                    (sample_bypass ? sample_quotient : quotient[sample_pos]);
                snap_remainder[snap_waddr] <= !sample_has ? {DATA_W{1'b0}} :
                    (sample_bypass ? sample_remainder : partial_rem[sample_pos]);
                snap_divisor[snap_waddr] <= !sample_has ? {DATA_W{1'b0}} :
                    (sample_bypass ? sample_divisor : divisor[sample_pos]);
            end
            if (snap_pop)
                snap_rptr <= snap_advance(snap_rptr);
        end
    end

    always @(posedge clk) begin
        if (pv && i_ce && o_snapshot_valid && o_snapshot_has_token)
            assert (o_snapshot_token_id == o_snapshot_watch_id);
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
