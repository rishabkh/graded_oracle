module residue_message_engine #(
    parameter integer WORD_W = 64,
    parameter integer DEPTH = 32
) (
    input  wire                 clk,
    input  wire                 i_ce,

    input  wire                 cfg_valid,
    output wire                 cfg_ready,
    input  wire [WORD_W-1:0]    cfg_modulus,

    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [WORD_W-1:0]    in_a,
    input  wire [WORD_W-1:0]    in_b,

    output wire                 out_valid,
    input  wire                 out_ready,
    output wire [WORD_W-1:0]    out_data
);
    localparam integer PTR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam integer COUNT_W = (DEPTH > 1) ? $clog2(DEPTH + 1) : 1;
    localparam integer REDUCE_W = $clog2(WORD_W + 2);

    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] DEPTH_COUNT = DEPTH;
    localparam [PTR_W-1:0] LAST_SLOT = DEPTH - 1;
    localparam [REDUCE_W-1:0] REDUCE_CYCLES = WORD_W + 1;

    localparam [1:0] P_IDLE   = 2'd0;
    localparam [1:0] P_ARM    = 2'd1;
    localparam [1:0] P_START  = 2'd2;
    localparam [1:0] P_FINISH = 2'd3;

    reg [WORD_W-1:0] a_mem [0:DEPTH-1];
    reg [WORD_W-1:0] b_mem [0:DEPTH-1];
    reg [WORD_W-1:0] m_mem [0:DEPTH-1];
    reg [PTR_W-1:0] rd_ptr;
    reg [PTR_W-1:0] wr_ptr;
    reg [COUNT_W-1:0] queued_count;

    reg [WORD_W-1:0] modulus;
    reg scope_armed;
    reg [1:0] phase;
    reg [WORD_W-1:0] op_a;
    reg [WORD_W-1:0] op_b;
    reg [WORD_W-1:0] op_modulus;
    reg [WORD_W:0] sum_shift;
    reg [WORD_W-1:0] remainder;
    reg [REDUCE_W-1:0] bits_left;
    reg [WORD_W-1:0] result;

    reg [WORD_W-1:0] arm_count;
    reg [WORD_W-1:0] start_count;
    reg [WORD_W-1:0] finish_count;
    reg [WORD_W-1:0] retired_count;

    wire [WORD_W-1:0] normalized_cfg;
    wire [WORD_W-1:0] enqueue_modulus;
    wire enqueue;
    wire dequeue;
    wire [WORD_W:0] trial_remainder;
    wire [WORD_W:0] corrected_remainder;

    // Configuration is independent of queue occupancy and output readiness.
    // Zero selects modulus one. An enqueue snapshots its modulus, so later
    // configuration writes cannot alter an already accepted command.
    assign normalized_cfg = (cfg_modulus == ZERO) ? ONE : cfg_modulus;
    assign cfg_ready = i_ce;
    assign enqueue_modulus = cfg_valid ? normalized_cfg : modulus;

    // Every operand word is accepted when storage is available. Readiness
    // does not depend on operand values or on another interface's valid.
    assign in_ready = i_ce && (queued_count < DEPTH_COUNT);
    assign enqueue = in_valid && in_ready;
    assign dequeue = i_ce && (phase == P_IDLE) &&
                     (queued_count != {COUNT_W{1'b0}});

    // i_ce qualifies transfers on every interface. While enabled, valid
    // depends only on a pending result, never on the receiver's ready.
    assign out_valid = i_ce && (phase == P_FINISH);
    assign out_data = result;

    // Bit-serial reduction accepts arbitrary unsigned operands, not just
    // operands that the sender has already reduced modulo the modulus.
    assign trial_remainder = {remainder, sum_shift[WORD_W]};
    assign corrected_remainder =
        (trial_remainder >= {1'b0, op_modulus}) ?
        (trial_remainder - {1'b0, op_modulus}) : trial_remainder;

    integer j;
    initial begin
        rd_ptr = {PTR_W{1'b0}};
        wr_ptr = {PTR_W{1'b0}};
        queued_count = {COUNT_W{1'b0}};
        modulus = ONE;
        scope_armed = 1'b0;
        phase = P_IDLE;
        op_a = ZERO;
        op_b = ZERO;
        op_modulus = ONE;
        sum_shift = {(WORD_W+1){1'b0}};
        remainder = ZERO;
        bits_left = {REDUCE_W{1'b0}};
        result = ZERO;
        arm_count = ZERO;
        start_count = ZERO;
        finish_count = ZERO;
        retired_count = ZERO;
        for (j = 0; j < DEPTH; j = j + 1) begin
            a_mem[j] = ZERO;
            b_mem[j] = ZERO;
            m_mem[j] = ONE;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (cfg_valid && cfg_ready) begin
                modulus <= normalized_cfg;
                scope_armed <= 1'b1;
            end

            if (enqueue) begin
                a_mem[wr_ptr] <= in_a;
                b_mem[wr_ptr] <= in_b;
                m_mem[wr_ptr] <= enqueue_modulus;
                scope_armed <= 1'b1;
                if (wr_ptr == LAST_SLOT)
                    wr_ptr <= {PTR_W{1'b0}};
                else
                    wr_ptr <= wr_ptr + 1'b1;
            end

            if (dequeue) begin
                if (rd_ptr == LAST_SLOT)
                    rd_ptr <= {PTR_W{1'b0}};
                else
                    rd_ptr <= rd_ptr + 1'b1;
            end

            case ({enqueue, dequeue})
                2'b10: queued_count <= queued_count + 1'b1;
                2'b01: queued_count <= queued_count - 1'b1;
                default: begin end
            endcase

            case (phase)
                P_IDLE: begin
                    if (dequeue) begin
                        op_a <= a_mem[rd_ptr];
                        op_b <= b_mem[rd_ptr];
                        op_modulus <= m_mem[rd_ptr];
                        arm_count <= arm_count + ONE;
                        phase <= P_ARM;
                    end
                end

                P_ARM: begin
                    sum_shift <= {1'b0, op_a} + {1'b0, op_b};
                    remainder <= ZERO;
                    bits_left <= REDUCE_CYCLES;
                    start_count <= start_count + ONE;
                    phase <= P_START;
                end

                P_START: begin
                    sum_shift <= {sum_shift[WORD_W-1:0], 1'b0};
                    remainder <= corrected_remainder[WORD_W-1:0];
                    bits_left <= bits_left - 1'b1;
                    if (bits_left == 1) begin
                        result <= corrected_remainder[WORD_W-1:0];
                        finish_count <= finish_count + ONE;
                        phase <= P_FINISH;
                    end
                end

                P_FINISH: begin
                    // Hold the result until its own receiver takes it.
                    // No new request or configuration is needed to retire it.
                    if (out_ready) begin
                        retired_count <= retired_count + ONE;
                        phase <= P_IDLE;
                    end
                end
            endcase
        end
    end

    // Completion ordinals must agree with both earlier processing stages.
    always @(*) begin
        if (scope_armed && (phase == P_FINISH))
            assert ((arm_count == start_count) &&
                    (start_count == finish_count));
    end
endmodule
