module feature_fold_queue #(
    parameter integer DATA_W = 64,
    parameter integer DEPTH = 4
) (
    input  wire                         clk,
    input  wire                         s_valid,
    output wire                         s_ready,
    input  wire [DATA_W-1:0]            s_data,
    output wire                         m_valid,
    input  wire                         m_ready,
    output wire [DATA_W-1:0]            m_data,
    output reg  [DATA_W-1:0]            active_check,
    output wire [$clog2(DEPTH):0]       level,
    output reg  [DEPTH*DATA_W-1:0]      words_flat,
    output reg  [DEPTH*DATA_W-1:0]      checks_flat
);
    // DEPTH is a power of two; pointers include one wrap bit.
    localparam integer PTR_W = $clog2(DEPTH);
    reg [DATA_W-1:0] data_mem [0:DEPTH-1];
    reg [DATA_W-1:0] check_mem [0:DEPTH-1];
    reg [PTR_W:0] rd_ptr;
    reg [PTR_W:0] wr_ptr;
    integer i;
    integer j;
    wire push = s_valid && s_ready;
    wire pop = m_valid && m_ready;
    assign level = wr_ptr - rd_ptr;
    assign s_ready = (level != DEPTH);
    assign m_valid = (wr_ptr != rd_ptr);
    assign m_data = data_mem[rd_ptr[PTR_W-1:0]];
    initial begin
        rd_ptr = {(PTR_W+1){1'b0}};
        wr_ptr = {(PTR_W+1){1'b0}};
        active_check = {DATA_W{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            data_mem[i] = {DATA_W{1'b0}};
            check_mem[i] = {DATA_W{1'b0}};
        end
    end
    always @(*) begin
        for (j = 0; j < DEPTH; j = j + 1) begin
            words_flat[j*DATA_W +: DATA_W] = data_mem[j];
            checks_flat[j*DATA_W +: DATA_W] = check_mem[j];
        end
    end
    always @(posedge clk) begin
        if (push) begin
            data_mem[wr_ptr[PTR_W-1:0]] <= s_data;
            check_mem[wr_ptr[PTR_W-1:0]] <= {
                {(DATA_W/2){1'b0}},
                (s_data[DATA_W-1:DATA_W/2] ^ s_data[DATA_W/2-1:0])
            };
            wr_ptr <= wr_ptr + 1'b1;
        end
        if (pop) begin
            active_check <= check_mem[rd_ptr[PTR_W-1:0]];
            rd_ptr <= rd_ptr + 1'b1;
        end
    end
endmodule

module feature_parity_deadline #(
    parameter integer DATA_W = 64,
    parameter integer COUNT_W = 64,
    parameter [COUNT_W-1:0] RESPONSE_CYCLES = 64'd4,
    parameter integer QUEUE_DEPTH = 4
) (
    input  wire                   clk,
    input  wire                   scope_open,
    input  wire                   scope_close,
    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [DATA_W-1:0]      in_data,
    output reg                    out_valid,
    input  wire                   out_ready,
    output wire [DATA_W-1:0]      out_data,
    output wire                   out_parity,
    output wire [COUNT_W-1:0]     out_deadline_stamp,
    output wire [$clog2(QUEUE_DEPTH):0] out_queue_level,
    output wire [DATA_W-1:0]      out_reference_fold
);
    // Supported parameters: DATA_W is divisible by four, COUNT_W >= 3,
    // and RESPONSE_CYCLES >= 4. QUEUE_DEPTH is a power of two.
    // A single engine services the queued words in arrival order.
    localparam [COUNT_W-1:0] C0 = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] C1 = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] C2 = C1 + C1;
    localparam [COUNT_W-1:0] C3 = C2 + C1;

    reg [DATA_W-1:0] word_q;
    reg [DATA_W-1:0] pair_q;
    reg [DATA_W-1:0] quad_q;
    reg              parity_q;
    reg [COUNT_W-1:0] phase;
    reg [COUNT_W-1:0] ticks_left;
    reg [COUNT_W-1:0] deadline_events;
    reg pending;
    reg window;
    reg past_valid;

    // Registered XOR tree: 64 -> 32 -> 16 -> 1 at default width.
    // Partial words retain the data-word width, with unused bits zeroed.
    wire [DATA_W-1:0] pair_from_word;
    wire [DATA_W-1:0] quad_from_pairs;
    assign pair_from_word = {
        {(DATA_W/2){1'b0}},
        (word_q[DATA_W-1:DATA_W/2] ^ word_q[DATA_W/2-1:0])
    };
    assign quad_from_pairs = {
        {(DATA_W-DATA_W/4){1'b0}},
        (pair_q[DATA_W/2-1:DATA_W/4] ^ pair_q[DATA_W/4-1:0])
    };

    wire queue_valid;
    wire [DATA_W-1:0] queue_data;
    wire [DATA_W-1:0] queue_check;
    wire [QUEUE_DEPTH*DATA_W-1:0] queue_words;
    wire [QUEUE_DEPTH*DATA_W-1:0] queue_checks;
    wire dispatch_ready = !pending && !out_valid;
    feature_fold_queue #(
        .DATA_W(DATA_W),
        .DEPTH(QUEUE_DEPTH)
    ) input_queue (
        .clk(clk),
        .s_valid(in_valid),
        .s_ready(in_ready),
        .s_data(in_data),
        .m_valid(queue_valid),
        .m_ready(dispatch_ready),
        .m_data(queue_data),
        .active_check(queue_check),
        .level(out_queue_level),
        .words_flat(queue_words),
        .checks_flat(queue_checks)
    );
    assign out_reference_fold = queue_check;
    assign out_data = word_q;
    assign out_parity = parity_q;
    assign out_deadline_stamp = deadline_events;

    wire accept = queue_valid && dispatch_ready;
    wire retire = out_valid && out_ready;
    wire service = pending && (!out_valid || out_ready);

    initial begin
        word_q = {DATA_W{1'b0}};
        pair_q = {DATA_W{1'b0}};
        quad_q = {DATA_W{1'b0}};
        parity_q = 1'b0;
        phase = C0;
        ticks_left = C0;
        deadline_events = C0;
        pending = 1'b0;
        out_valid = 1'b0;
        window = 1'b0;
        past_valid = 1'b0;
    end

    always @(posedge clk) begin
        // Latched between-scope window; closing has priority.
        if (scope_close)
            window <= 1'b0;
        else if (scope_open)
            window <= 1'b1;

        if (accept || retire || service || scope_open || scope_close)
            past_valid <= 1'b1;

        if (retire)
            out_valid <= 1'b0;

        if (accept) begin
            word_q <= queue_data;
            pending <= 1'b1;
            phase <= C0;
            ticks_left <= RESPONSE_CYCLES;
        end else if (service) begin
            if (ticks_left != C0)
                ticks_left <= ticks_left - C1;

            // A deadline rollover is recorded even if validation fails.
            if (ticks_left == C1)
                deadline_events <= deadline_events + C1;

            if (phase == C0) begin
                pair_q <= pair_from_word;
                phase <= C1;
            end else if (phase == C1) begin
                quad_q <= quad_from_pairs;
                phase <= C2;
            end else if (phase == C2) begin
                parity_q <= ^quad_q;
                phase <= C3;
            end else if (phase == RESPONSE_CYCLES - C1) begin
                // End-to-end parity validation qualifies publication.
                if (parity_q == (^queue_check)) begin
                    pending <= 1'b0;
                    out_valid <= 1'b1;
                    ticks_left <= C0;
                    phase <= C0;
                end
            end else begin
                phase <= phase + C1;
            end
        end
    end

    // An outstanding request must not survive a deadline rollover.
    // Successful completion changes pending, exempting that transition.
    always @(posedge clk)
        if (past_valid && window && pending && $stable(pending))
            assert ($stable(deadline_events));
endmodule
