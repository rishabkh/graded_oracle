module layout_booth_scale #(
    parameter integer WORD_W = 128,
    parameter integer DEPTH = 16
) (
    input  wire                    clk,
    input  wire                    i_ce,
    input  wire                    in_valid,
    output wire                    in_ready,
    input  wire [WORD_W-1:0]       in_span,
    input  wire [WORD_W-1:0]       in_scale,
    output wire                    out_valid,
    input  wire                    out_ready,
    output reg  [2*WORD_W-1:0]     out_product
);
    // Signed coordinate scaling. WORD_W is at least two; DEPTH is positive.
    // External handshakes occur only on enabled clock edges.
    localparam integer ACC_W = 2 * WORD_W;
    localparam integer DIGITS = (WORD_W + 2) / 3;
    localparam integer BOOTH_W = 3 * DIGITS + 1;
    localparam integer DIGIT_CW = (DIGITS < 2) ? 1 : $clog2(DIGITS + 1);
    localparam integer PTR_W = (DEPTH < 2) ? 1 : $clog2(DEPTH);
    localparam integer FIFO_CW = (DEPTH < 2) ? 1 : $clog2(DEPTH + 1);
    localparam integer SHIFT_W = (3 * DIGITS < 2) ? 1 : $clog2(3 * DIGITS);

    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] WORD_THREE = {{(WORD_W-2){1'b0}}, 2'b11};
    localparam [ACC_W-1:0] ACC_ZERO = {ACC_W{1'b0}};
    localparam [ACC_W-1:0] ACC_ONE = {{(ACC_W-1){1'b0}}, 1'b1};
    localparam [ACC_W-1:0] ACC_THREE = {{(ACC_W-2){1'b0}}, 2'b11};
    localparam [ACC_W:0] PP_ZERO = {(ACC_W+1){1'b0}};
    localparam [BOOTH_W-1:0] BOOTH_ZERO = {BOOTH_W{1'b0}};
    localparam [BOOTH_W-1:0] BOOTH_SIX = {{(BOOTH_W-3){1'b0}}, 3'b110};
    localparam [DIGIT_CW-1:0] DIGIT_ZERO = {DIGIT_CW{1'b0}};
    localparam [DIGIT_CW-1:0] DIGIT_ONE = {{(DIGIT_CW-1){1'b0}}, 1'b1};
    localparam [DIGIT_CW-1:0] DIGIT_LIMIT = DIGITS;
    localparam [PTR_W-1:0] PTR_ZERO = {PTR_W{1'b0}};
    localparam [PTR_W-1:0] PTR_ONE = {{(PTR_W-1){1'b0}}, 1'b1};
    localparam [PTR_W-1:0] LAST_PTR = DEPTH - 1;
    localparam [FIFO_CW-1:0] FIFO_ZERO = {FIFO_CW{1'b0}};
    localparam [FIFO_CW-1:0] FIFO_ONE = {{(FIFO_CW-1){1'b0}}, 1'b1};
    localparam [FIFO_CW-1:0] FIFO_LIMIT = DEPTH;

    reg [WORD_W-1:0] a_reg, b_reg;
    reg [ACC_W-1:0] triple_a;
    reg [BOOTH_W-1:0] booth_bits;
    reg [DIGIT_CW-1:0] generated, retired;

    // Each queue entry contains a Booth coefficient sign and an aligned
    // multiple. Count, not a sum of valid bits, tracks occupied entries.
    reg [ACC_W:0] booth_fifo [0:DEPTH-1];
    reg [PTR_W-1:0] wr_ptr, rd_ptr;
    reg [FIFO_CW-1:0] fifo_count;

    // Registered reduction outputs feed the separate final-add stage.
    reg [ACC_W-1:0] pos_sum, neg_sum;
    reg result_valid;
    reg window;

    wire [ACC_W-1:0] a_ext = {{(ACC_W-WORD_W){a_reg[WORD_W-1]}}, a_reg};
    wire [ACC_W-1:0] input_a_ext = {{(ACC_W-WORD_W){in_span[WORD_W-1]}}, in_span};
    wire [PTR_W-1:0] wr_next = (wr_ptr == LAST_PTR) ? PTR_ZERO : wr_ptr + PTR_ONE;
    wire [PTR_W-1:0] rd_next = (rd_ptr == LAST_PTR) ? PTR_ZERO : rd_ptr + PTR_ONE;

    assign in_ready = i_ce && !window;
    assign out_valid = i_ce && result_valid;

    wire make_pp = window && !result_valid &&
                   (generated < DIGIT_LIMIT) && (fifo_count < FIFO_LIMIT);
    wire reduce_pp = window && !result_valid && (fifo_count != FIFO_ZERO);

    // Adjacent four-bit groups overlap by one bit because the signed
    // multiplier shift register advances three bits per generated digit.
    reg [ACC_W-1:0] selected_multiple;
    reg selected_negative;
    always @(*) begin
        selected_multiple = ACC_ZERO;
        selected_negative = 1'b0;
        case (booth_bits[3:0])
            4'b0000, 4'b1111: begin
                selected_multiple = ACC_ZERO;
            end
            4'b0001, 4'b0010: begin
                selected_multiple = a_ext;
            end
            4'b0011, 4'b0100: begin
                selected_multiple = a_ext << 1'b1;
            end
            4'b0101, 4'b0110: begin
                selected_multiple = triple_a;
            end
            4'b0111: begin
                selected_multiple = a_ext << 2'd2;
            end
            4'b1000: begin
                selected_multiple = a_ext << 2'd2;
                selected_negative = 1'b1;
            end
            4'b1001, 4'b1010: begin
                selected_multiple = triple_a;
                selected_negative = 1'b1;
            end
            4'b1011, 4'b1100: begin
                selected_multiple = a_ext << 1'b1;
                selected_negative = 1'b1;
            end
            4'b1101, 4'b1110: begin
                selected_multiple = a_ext;
                selected_negative = 1'b1;
            end
            default: begin
                selected_multiple = ACC_ZERO;
                selected_negative = 1'b0;
            end
        endcase
    end

    wire [SHIFT_W-1:0] pp_shift = generated * 2'd3;
    wire [ACC_W-1:0] aligned_multiple = selected_multiple << pp_shift;
    wire [ACC_W:0] recoded_pp = {selected_negative, aligned_multiple};

    integer init_i;
    initial begin
        a_reg = WORD_ZERO;
        b_reg = WORD_ZERO;
        triple_a = ACC_ZERO;
        booth_bits = BOOTH_ZERO;
        generated = DIGIT_ZERO;
        retired = DIGIT_ZERO;
        wr_ptr = PTR_ZERO;
        rd_ptr = PTR_ZERO;
        fifo_count = FIFO_ZERO;
        pos_sum = ACC_ZERO;
        neg_sum = ACC_ZERO;
        out_product = ACC_ZERO;
        result_valid = 1'b0;
        window = 1'b0;
        for (init_i = 0; init_i < DEPTH; init_i = init_i + 1)
            booth_fifo[init_i] = PP_ZERO;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (!window) begin
                if (in_valid) begin
                    // Acceptance opens the scope and precomputes 3A.
                    window <= 1'b1;
                    result_valid <= 1'b0;
                    a_reg <= in_span;
                    b_reg <= in_scale;
                    triple_a <= input_a_ext + (input_a_ext << 1'b1);
                    booth_bits <= {{(BOOTH_W-WORD_W-1){in_scale[WORD_W-1]}}, in_scale, 1'b0};
                    generated <= DIGIT_ZERO;
                    retired <= DIGIT_ZERO;
                    wr_ptr <= PTR_ZERO;
                    rd_ptr <= PTR_ZERO;
                    fifo_count <= FIFO_ZERO;
                    pos_sum <= ACC_ZERO;
                    neg_sum <= ACC_ZERO;
                end
            end else if (result_valid) begin
                if (out_ready) begin
                    // Delivery closes the scope; another command may follow.
                    result_valid <= 1'b0;
                    window <= 1'b0;
                end
            end else begin
                // Recoding stage and its circular partial-product buffer.
                if (make_pp) begin
                    booth_fifo[wr_ptr] <= recoded_pp;
                    wr_ptr <= wr_next;
                    generated <= generated + DIGIT_ONE;
                    booth_bits <= $signed(booth_bits) >>> 2'd3;
                end

                // Reduction drains independently of further input commands
                // and independently of the output receiver's readiness.
                if (reduce_pp) begin
                    if (booth_fifo[rd_ptr][ACC_W])
                        neg_sum <= neg_sum + booth_fifo[rd_ptr][ACC_W-1:0];
                    else
                        pos_sum <= pos_sum + booth_fifo[rd_ptr][ACC_W-1:0];
                    rd_ptr <= rd_next;
                    retired <= retired + DIGIT_ONE;
                end

                case ({make_pp, reduce_pp})
                    2'b10: fifo_count <= fifo_count + FIFO_ONE;
                    2'b01: fifo_count <= fifo_count - FIFO_ONE;
                    default: fifo_count <= fifo_count;
                endcase

                // Final-add pipeline stage: subtraction is addition of the
                // two's-complement negative subtotal, modulo the product width.
                if ((retired == DIGIT_LIMIT) && (fifo_count == FIFO_ZERO)) begin
                    out_product <= pos_sum + (~neg_sum) + ACC_ONE;
                    result_valid <= 1'b1;
                end
            end
        end
    end

    always @(posedge clk)
        if (window && result_valid && (b_reg == WORD_THREE))
            assert (out_product == (a_ext + (a_ext << 1'b1)));
endmodule
