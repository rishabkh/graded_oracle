module pixel_gain_truncated #(
    parameter integer WORD_W = 32
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_bias_valid,
    input  wire [WORD_W-1:0]     i_bias,
    output wire                  o_bias_ready,
    input  wire                  i_in_valid,
    input  wire [WORD_W-1:0]     i_pixel,
    input  wire [WORD_W-1:0]     i_gain,
    output wire                  o_in_ready,
    input  wire                  i_out_ready,
    output wire                  o_out_valid,
    output wire [WORD_W-1:0]     o_pixel,
    output wire [WORD_W-1:0]     o_checkword
);
    // WORD_W must be at least four. All arithmetic wraps at WORD_W bits.
    localparam integer CUT0 = (WORD_W + 2) / 3;
    localparam integer CUT1 = (2 * WORD_W + 2) / 3;
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ST_IDLE = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ST_BUILD = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] ST_FINISH = {{(WORD_W-2){1'b0}}, 2'b10};
    localparam [WORD_W-1:0] DEFAULT_BIAS = {{(WORD_W-4){1'b0}}, 4'd8};

    reg [WORD_W-1:0] phase;
    reg [WORD_W-1:0] cfg_bias, bias_latched;
    reg [WORD_W-1:0] pixel_reg, gain_reg;
    reg [WORD_W-1:0] lane0, lane1, lane2;
    reg [WORD_W-1:0] pair01, pair12, pair20;
    reg [WORD_W-1:0] result_reg, check_reg;
    reg pending, armed;

    reg [WORD_W-1:0] columns0, columns1, columns2;
    integer row;

    // Omit every partial-product bit below column WORD_W.
    // Row zero is therefore omitted completely. Each retained row is
    // expressed directly in upper-product units; no full product exists.
    always @(*) begin
        columns0 = ZERO;
        columns1 = ZERO;
        columns2 = ZERO;
        for (row = 1; row < WORD_W; row = row + 1) begin
            if (gain_reg[row]) begin
                if (row < CUT0)
                    columns0 = columns0 + (pixel_reg >> (WORD_W-row));
                else if (row < CUT1)
                    columns1 = columns1 + (pixel_reg >> (WORD_W-row));
                else
                    columns2 = columns2 + (pixel_reg >> (WORD_W-row));
            end
        end
    end

    wire [WORD_W-1:0] build0 = columns0 + bias_latched;
    // These upper bits contain no retained column in this row group.
    wire [WORD_W-1:0] build1 =
        {{(WORD_W-CUT1){1'b0}}, columns1[CUT1-1:0]};
    wire [WORD_W-1:0] build2 = columns2;

    // Transfers occur only on enabled clocks. Output validity never
    // depends on the receiver's ready input.
    assign o_bias_ready = i_ce;
    assign o_in_ready = i_ce && (phase == ST_IDLE) && !pending;
    assign o_out_valid = i_ce && pending;
    assign o_pixel = result_reg;
    assign o_checkword = check_reg;

    initial begin
        phase = ST_IDLE;
        cfg_bias = DEFAULT_BIAS;
        bias_latched = ZERO;
        pixel_reg = ZERO;
        gain_reg = ZERO;
        lane0 = ZERO;
        lane1 = ZERO;
        lane2 = ZERO;
        pair01 = ZERO;
        pair12 = ZERO;
        pair20 = ZERO;
        result_reg = ZERO;
        check_reg = ZERO;
        pending = 1'b0;
        armed = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_bias_valid)
                cfg_bias <= i_bias;

            if (pending && i_out_ready)
                pending <= 1'b0;

            case (phase)
                ST_IDLE: begin
                    if (i_in_valid && o_in_ready) begin
                        pixel_reg <= i_pixel;
                        gain_reg <= i_gain;
                        // Forward a simultaneous configuration update.
                        bias_latched <= i_bias_valid ? i_bias : cfg_bias;
                        phase <= ST_BUILD;
                    end
                end
                ST_BUILD: begin
                    lane0 <= build0;
                    lane1 <= build1;
                    lane2 <= build2;
                    // Overlapping row-group checksums accompany the data.
                    pair01 <= build0 + build1;
                    pair12 <= build1 + build2;
                    pair20 <= build2 + build0;
                    phase <= ST_FINISH;
                end
                ST_FINISH: begin
                    result_reg <= lane0 + lane1 + lane2;
                    check_reg <= pair01 + pair12 + pair20;
                    pending <= 1'b1;
                    // Q: the first completed pixel multiplication.
                    armed <= 1'b1;
                    phase <= ST_IDLE;
                end
                default: phase <= ST_IDLE;
            endcase
        end
    end

    // Each row group occurs twice in the overlapping checksum.
    always @(posedge clk)
        if (armed)
            assert (check_reg == {result_reg[WORD_W-2:0], 1'b0});
endmodule
