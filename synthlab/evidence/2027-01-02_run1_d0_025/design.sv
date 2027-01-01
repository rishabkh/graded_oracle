module video_booth_multiplier #(
    parameter integer WORD_W = 128
) (
    input  wire                      clk,
    input  wire                      i_ce,
    input  wire                      i_valid,
    output wire                      o_ready,
    input  wire signed [WORD_W-1:0]   i_multiplicand,
    input  wire signed [WORD_W-1:0]   i_multiplier,
    output wire                      o_valid,
    input  wire                      i_ready,
    output wire signed [2*WORD_W-1:0] o_product
);
    // WORD_W must be at least two.
    localparam integer PROD_W = 2*WORD_W;
    localparam integer GROUPS = (WORD_W+1)/2;
    localparam integer INDEX_W = (GROUPS > 1) ? $clog2(GROUPS) : 1;
    localparam [INDEX_W-1:0] LAST_GROUP = GROUPS-1;
    localparam [1:0] PH_IDLE    = 2'd0;
    localparam [1:0] PH_ISSUE   = 2'd1;
    localparam [1:0] PH_DRAIN   = 2'd2;
    localparam [1:0] PH_PRESENT = 2'd3;

    reg [1:0] phase;
    reg [WORD_W-1:0] multiplicand_cfg;
    reg signed [WORD_W:0] multiplier_bits;
    reg [INDEX_W-1:0] group_index;

    // Signed Booth digits: 000=0, 001=1, 010=2, 111=-1, 110=-2.
    reg [2:0] digit;
    reg [2:0] history_bits;
    reg [PROD_W-1:0] digit_operand;
    reg digit_valid;

    reg [PROD_W-1:0] partial_product;
    reg [PROD_W-1:0] history_partial;
    reg partial_valid;
    reg [PROD_W-1:0] acc_product;
    reg [PROD_W-1:0] history_acc;

    reg [PROD_W-1:0] result_product;
    reg result_valid;
    reg window;

    wire [2:0] issue_bits = multiplier_bits[2:0];
    wire [2:0] issue_digit =
        ((issue_bits == 3'b000) || (issue_bits == 3'b111)) ? 3'b000 :
        ((issue_bits == 3'b001) || (issue_bits == 3'b010)) ? 3'b001 :
         (issue_bits == 3'b011) ? 3'b010 :
         (issue_bits == 3'b100) ? 3'b110 : 3'b111;

    wire [2:0] history_digit =
        ((history_bits == 3'b000) || (history_bits == 3'b111)) ? 3'b000 :
        ((history_bits == 3'b001) || (history_bits == 3'b010)) ? 3'b001 :
         (history_bits == 3'b011) ? 3'b010 :
         (history_bits == 3'b100) ? 3'b110 : 3'b111;

    wire [PROD_W-1:0] decoded_term =
        (digit == 3'b001) ? digit_operand :
        (digit == 3'b010) ? (digit_operand << 1) :
        (digit == 3'b111) ? -digit_operand :
        (digit == 3'b110) ? -(digit_operand << 1) :
                            {PROD_W{1'b0}};

    wire [PROD_W-1:0] historical_term =
        (history_digit == 3'b001) ? digit_operand :
        (history_digit == 3'b010) ? (digit_operand << 1) :
        (history_digit == 3'b111) ? -digit_operand :
        (history_digit == 3'b110) ? -(digit_operand << 1) :
                                    {PROD_W{1'b0}};

    // Transfers occur only on enabled clocks. A pending result does not
    // depend on i_ready, and remains stored throughout backpressure.
    assign o_ready = i_ce && (phase == PH_IDLE);
    assign o_valid = i_ce && result_valid;
    assign o_product = result_product;

    initial begin
        phase = PH_IDLE;
        multiplicand_cfg = {WORD_W{1'b0}};
        multiplier_bits = {(WORD_W+1){1'b0}};
        group_index = {INDEX_W{1'b0}};
        digit = 3'b000;
        history_bits = 3'b000;
        digit_operand = {PROD_W{1'b0}};
        digit_valid = 1'b0;
        partial_product = {PROD_W{1'b0}};
        history_partial = {PROD_W{1'b0}};
        partial_valid = 1'b0;
        acc_product = {PROD_W{1'b0}};
        history_acc = {PROD_W{1'b0}};
        result_product = {PROD_W{1'b0}};
        result_valid = 1'b0;
        window = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (phase)
                PH_IDLE: begin
                    if (i_valid) begin
                        multiplicand_cfg <= i_multiplicand;
                        multiplier_bits <= {i_multiplier, 1'b0};
                        group_index <= {INDEX_W{1'b0}};
                        digit <= 3'b000;
                        history_bits <= 3'b000;
                        digit_operand <= {PROD_W{1'b0}};
                        digit_valid <= 1'b0;
                        partial_product <= {PROD_W{1'b0}};
                        history_partial <= {PROD_W{1'b0}};
                        partial_valid <= 1'b0;
                        acc_product <= {PROD_W{1'b0}};
                        history_acc <= {PROD_W{1'b0}};
                        result_product <= {PROD_W{1'b0}};
                        result_valid <= 1'b0;
                        window <= 1'b1;
                        phase <= PH_ISSUE;
                    end
                end

                PH_ISSUE: begin
                    result_valid <= 1'b0;

                    // Register the recoded digit and its raw-bit history.
                    digit <= issue_digit;
                    history_bits <= issue_bits;
                    digit_operand <=
                        {{WORD_W{multiplicand_cfg[WORD_W-1]}},
                          multiplicand_cfg} << {group_index, 1'b0};
                    digit_valid <= 1'b1;
                    multiplier_bits <= multiplier_bits >>> 2;

                    // Expand the preceding digit through both paths.
                    partial_product <= decoded_term;
                    history_partial <= historical_term;
                    partial_valid <= digit_valid;

                    // Retire the preceding partial product.
                    if (partial_valid) begin
                        acc_product <= acc_product + partial_product;
                        history_acc <= history_acc + history_partial;
                    end

                    if (group_index == LAST_GROUP)
                        phase <= PH_DRAIN;
                    else
                        group_index <= group_index + 1'b1;
                end

                PH_DRAIN: begin
                    result_valid <= 1'b0;
                    digit_valid <= 1'b0;
                    partial_valid <= digit_valid;
                    partial_product <= decoded_term;
                    history_partial <= historical_term;

                    if (partial_valid) begin
                        acc_product <= acc_product + partial_product;
                        history_acc <= history_acc + history_partial;
                    end

                    if (!digit_valid && partial_valid)
                        phase <= PH_PRESENT;
                end

                PH_PRESENT: begin
                    if (!result_valid) begin
                        // Both accumulators have stopped before publication.
                        result_product <= acc_product;
                        result_valid <= 1'b1;
                    end else if (i_ready) begin
                        result_valid <= 1'b0;
                        window <= 1'b0;
                        phase <= PH_IDLE;
                    end
                end
            endcase
        end
    end

    always @(posedge clk) begin
        if (window && result_valid)
            assert (result_product == history_acc);
    end
endmodule
