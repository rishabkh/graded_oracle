module checked_brent_kung_issue #(
    parameter integer WORD_W = 16,
    parameter integer MAX_CYCLES = 4
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [WORD_W-1:0]     i_a,
    input  wire [WORD_W-1:0]     i_b,
    output wire                  o_valid,
    input  wire                  i_ready,
    output wire [WORD_W-1:0]     o_sum,
    output wire                  o_carry
);
    // WORD_W is at least two. The default implements a 16-bit adder.
    localparam integer LEVELS = $clog2(WORD_W);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] BUDGET = WORD_W'(MAX_CYCLES);

    reg occupied;
    reg pv;
    reg [WORD_W-1:0] deadline;
    reg [WORD_W-1:0] operand_a;
    reg [WORD_W-1:0] operand_b;

    // The only registered boundary in the prefix datapath lies between
    // its forward reduction tree and backward distribution tree.
    reg [WORD_W-1:0] middle_g;
    reg [WORD_W-1:0] middle_p;
    reg [WORD_W-1:0] middle_x;

    wire [WORD_W-1:0] forward_g [0:LEVELS];
    wire [WORD_W-1:0] forward_p [0:LEVELS];
    wire [WORD_W-1:0] check_g [0:LEVELS];
    wire [WORD_W-1:0] check_p [0:LEVELS];

    assign forward_g[0] = i_a & i_b;
    assign forward_p[0] = i_a ^ i_b;
    assign check_g[0] = operand_a & operand_b;
    assign check_p[0] = operand_a ^ operand_b;

    // Brent-Kung forward tree: combine only the right endpoint of each
    // aligned group. The check network describes the captured operands.
    generate
        for (genvar level = 0; level < LEVELS; level = level + 1) begin : up
            localparam integer HALF = (1 << level);
            localparam integer SPAN = (2 << level);
            for (genvar bitno = 0; bitno < WORD_W; bitno = bitno + 1) begin : bit_up
                if (((bitno + 1) % SPAN) == 0) begin : combine
                    assign forward_g[level+1][bitno] =
                        forward_g[level][bitno] |
                        (forward_p[level][bitno] & forward_g[level][bitno-HALF]);
                    assign forward_p[level+1][bitno] =
                        forward_p[level][bitno] & forward_p[level][bitno-HALF];
                    assign check_g[level+1][bitno] =
                        check_g[level][bitno] |
                        (check_p[level][bitno] & check_g[level][bitno-HALF]);
                    assign check_p[level+1][bitno] =
                        check_p[level][bitno] & check_p[level][bitno-HALF];
                end else begin : bypass
                    assign forward_g[level+1][bitno] = forward_g[level][bitno];
                    assign forward_p[level+1][bitno] = forward_p[level][bitno];
                    assign check_g[level+1][bitno] = check_g[level][bitno];
                    assign check_p[level+1][bitno] = check_p[level][bitno];
                end
            end
        end
    endgenerate

    wire [WORD_W-1:0] expected_g = check_g[LEVELS];
    wire [WORD_W-1:0] expected_p = check_p[LEVELS];

    wire [WORD_W-1:0] backward_g [0:LEVELS-1];
    wire [WORD_W-1:0] backward_p [0:LEVELS-1];
    assign backward_g[0] = middle_g;
    assign backward_p[0] = middle_p;

    // Brent-Kung backward tree: distribute prefixes into the gaps left
    // by the forward tree, using successively smaller group sizes.
    generate
        for (genvar level = 0; level < LEVELS-1; level = level + 1) begin : down
            localparam integer DIST = (1 << (LEVELS-2-level));
            localparam integer FIRST = 3*DIST - 1;
            for (genvar bitno = 0; bitno < WORD_W; bitno = bitno + 1) begin : bit_down
                if ((bitno >= FIRST) && (((bitno-FIRST) % (2*DIST)) == 0)) begin : combine
                    assign backward_g[level+1][bitno] =
                        backward_g[level][bitno] |
                        (backward_p[level][bitno] & backward_g[level][bitno-DIST]);
                    assign backward_p[level+1][bitno] =
                        backward_p[level][bitno] & backward_p[level][bitno-DIST];
                end else begin : bypass
                    assign backward_g[level+1][bitno] = backward_g[level][bitno];
                    assign backward_p[level+1][bitno] = backward_p[level][bitno];
                end
            end
        end
    endgenerate

    assign o_sum = middle_x ^
                   {backward_g[LEVELS-1][WORD_W-2:0], 1'b0};
    assign o_carry = backward_g[LEVELS-1][WORD_W-1];

    // Independent architectural check before publishing a response.
    // The reference uses a word-sized addition and unsigned overflow test.
    wire [WORD_W-1:0] reference_sum = operand_a + operand_b;
    wire reference_carry = (reference_sum < operand_a);
    wire result_checked = (o_sum == reference_sum) &&
                          (o_carry == reference_carry);

    assign o_valid = occupied && result_checked;
    assign o_ready = !occupied || (o_valid && i_ready);

    // Interface clock enable: both controls low freeze every register.
    // A real accepted operation needs no subsequent activity to produce
    // valid: its registered midpoint immediately feeds the backward tree.
    wire advance = i_valid || i_ready;

    initial begin
        occupied = 1'b0;
        pv = 1'b0;
        deadline = ZERO;
        operand_a = ZERO;
        operand_b = ZERO;
        middle_g = ZERO;
        middle_p = ZERO;
        middle_x = ZERO;
    end

    always @(posedge clk) begin
        if (advance) begin
            pv <= 1'b1;

            // Countdown measures enabled interface cycles since acceptance.
            // Expiration after a response is available is harmless: a
            // receiver may back-pressure that response indefinitely.
            if (occupied && (deadline != ZERO))
                deadline <= deadline - ONE;

            if (o_valid && i_ready) begin
                occupied <= 1'b0;
                deadline <= ZERO;
            end

            // Acceptance wins over retirement, allowing replacement.
            // No operand state changes while an offered item is refused.
            if (i_valid && o_ready) begin
                occupied <= 1'b1;
                deadline <= BUDGET;
                operand_a <= i_a;
                operand_b <= i_b;
                middle_g <= forward_g[LEVELS];
                middle_p <= forward_p[LEVELS];
                middle_x <= forward_p[0];
            end
        end
    end

    // Previous-cycle bounded response obligation: after an enabled cycle
    // with a request present, it has retired, its response is available,
    // or its completion countdown must still be nonzero.
    always @(posedge clk) begin
        if (pv && $past(advance && occupied))
            assert (!occupied || o_valid || (deadline != ZERO));
    end
endmodule
