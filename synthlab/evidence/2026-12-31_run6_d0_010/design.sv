module instrumented_shift_pipeline #(
    parameter integer DATA_WIDTH = 64,
    parameter integer COUNT_WIDTH = 64,
    parameter integer DEPTH = 32,
    parameter integer AMOUNT_BITS = $clog2(DATA_WIDTH)
) (
    input  wire                     clk,
    input  wire                     i_ce,
    input  wire                     in_valid,
    output wire                     in_ready,
    input  wire [DATA_WIDTH-1:0]    in_data,
    input  wire [AMOUNT_BITS-1:0]   in_amount,
    input  wire                     in_open,
    input  wire                     in_close,
    output wire                     out_valid,
    output wire [DATA_WIDTH-1:0]    out_data,
    output wire                     out_close,
    output wire                     full,
    output wire                     empty,
    output reg  [COUNT_WIDTH-1:0]   issued,
    output reg  [COUNT_WIDTH-1:0]   crossed_a,
    output reg  [COUNT_WIDTH-1:0]   crossed_b,
    output reg  [COUNT_WIDTH-1:0]   retired
);
    // Supported configurations: DEPTH >= 3 and power-of-two DATA_WIDTH >= 32.
    // The input uses valid/ready. The output is an always-accepting stream:
    // every asserted out_valid denotes one delivered word, with no ready port.
    // i_ce pauses the entire pipeline and suppresses output delivery beats.
    // Thus in_ready == 0 and in_valid == 0 imply that all state is stationary.
    localparam integer A_END = DEPTH / 3;
    localparam integer B_END = (2 * DEPTH) / 3;
    localparam integer A_LEN = A_END;
    localparam integer B_LEN = B_END - A_END;
    localparam integer C_LEN = DEPTH - B_END;
    localparam [COUNT_WIDTH-1:0] A_CAP = A_LEN;
    localparam [COUNT_WIDTH-1:0] B_CAP = B_LEN;
    localparam [COUNT_WIDTH-1:0] C_CAP = C_LEN;
    localparam [COUNT_WIDTH-1:0] DEPTH_WORD = DEPTH;

    reg [DATA_WIDTH-1:0] partial [0:DEPTH-1];
    reg [DEPTH-1:0] valid;
    reg [DEPTH-1:0] close_tag;
    reg [COUNT_WIDTH-1:0] occ_a;
    reg [COUNT_WIDTH-1:0] occ_b;
    reg [COUNT_WIDTH-1:0] occ_c;
    reg window;

    wire [COUNT_WIDTH-1:0] sum_a [0:A_LEN];
    wire [COUNT_WIDTH-1:0] sum_b [0:B_LEN];
    wire [COUNT_WIDTH-1:0] sum_c [0:C_LEN];
    wire [COUNT_WIDTH-1:0] pop_a;
    wire [COUNT_WIDTH-1:0] pop_b;
    wire [COUNT_WIDTH-1:0] pop_c;

    assign sum_a[0] = 64'd0;
    assign sum_b[0] = 64'd0;
    assign sum_c[0] = 64'd0;

    genvar a;
    generate
        for (a = 0; a < A_LEN; a = a + 1) begin : population_a
            assign sum_a[a+1] = sum_a[a]
                + {{(COUNT_WIDTH-1){1'b0}}, valid[a]};
        end
    endgenerate
    genvar b;
    generate
        for (b = 0; b < B_LEN; b = b + 1) begin : population_b
            assign sum_b[b+1] = sum_b[b]
                + {{(COUNT_WIDTH-1){1'b0}}, valid[A_END+b]};
        end
    endgenerate
    genvar c;
    generate
        for (c = 0; c < C_LEN; c = c + 1) begin : population_c
            assign sum_c[c+1] = sum_c[c]
                + {{(COUNT_WIDTH-1){1'b0}}, valid[B_END+c]};
        end
    endgenerate

    assign pop_a = sum_a[A_LEN];
    assign pop_b = sum_b[B_LEN];
    assign pop_c = sum_c[C_LEN];

    assign in_ready = i_ce;
    assign out_valid = i_ce && valid[DEPTH-1];
    assign out_close = close_tag[DEPTH-1];
    assign full = ((issued - retired) == DEPTH_WORD);
    assign empty = (occ_a == 64'd0)
                && (occ_b == 64'd0)
                && (occ_c == 64'd0);

    initial begin
        valid = {DEPTH{1'b0}};
        close_tag = {DEPTH{1'b0}};
        issued = 64'd0;
        crossed_a = 64'd0;
        crossed_b = 64'd0;
        retired = 64'd0;
        occ_a = 64'd0;
        occ_b = 64'd0;
        occ_c = 64'd0;
        window = 1'b0;
    end

    // Four cumulative flow meters delimit three physical pipeline regions.
    always @(posedge clk) begin
        if (i_ce) begin
            if (in_valid)
                issued <= issued + 64'd1;
            if (valid[A_END-1])
                crossed_a <= crossed_a + 64'd1;
            if (valid[B_END-1])
                crossed_b <= crossed_b + 64'd1;
            if (valid[DEPTH-1])
                retired <= retired + 64'd1;

            occ_a <= occ_a
                + {{(COUNT_WIDTH-1){1'b0}}, in_valid}
                - {{(COUNT_WIDTH-1){1'b0}}, valid[A_END-1]};
            occ_b <= occ_b
                + {{(COUNT_WIDTH-1){1'b0}}, valid[A_END-1]}
                - {{(COUNT_WIDTH-1){1'b0}}, valid[B_END-1]};
            occ_c <= occ_c
                + {{(COUNT_WIDTH-1){1'b0}}, valid[B_END-1]}
                - {{(COUNT_WIDTH-1){1'b0}}, valid[DEPTH-1]};

            // Q: accept an opening word. R: deliver a closing word.
            // A simultaneous opening starts the next monitoring window.
            if (in_valid && in_open)
                window <= 1'b1;
            else if (valid[DEPTH-1] && close_tag[DEPTH-1])
                window <= 1'b0;
        end
    end

    // Registered barrel-shift groups consume amount bits 0, then 2:1,
    // then bit 3. The remaining high bits drive the final output mux layers.
    // Amount fields are control bits and shrink as their bits are consumed.
    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : stage
            localparam integer REM_BITS = AMOUNT_BITS
                - ((g >= B_END) ? 4 : ((g >= A_END) ? 3 : 1));
            reg [REM_BITS-1:0] remaining;

            initial begin
                partial[g] = {DATA_WIDTH{1'b0}};
                remaining = {REM_BITS{1'b0}};
            end

            if (g == 0) begin : ingress
                always @(posedge clk) begin
                    if (i_ce) begin
                        valid[g] <= in_valid;
                        if (in_valid) begin
                            partial[g] <= in_data << in_amount[0];
                            remaining <= in_amount >> 64'd1;
                            close_tag[g] <= in_close;
                        end
                    end
                end
            end else if (g == A_END) begin : second_shift
                always @(posedge clk) begin
                    if (i_ce) begin
                        valid[g] <= valid[g-1];
                        if (valid[g-1]) begin
                            partial[g] <= partial[g-1]
                                << {stage[g-1].remaining[1:0], 1'b0};
                            remaining <= stage[g-1].remaining >> 64'd2;
                            close_tag[g] <= close_tag[g-1];
                        end
                    end
                end
            end else if (g == B_END) begin : third_shift
                always @(posedge clk) begin
                    if (i_ce) begin
                        valid[g] <= valid[g-1];
                        if (valid[g-1]) begin
                            partial[g] <= partial[g-1]
                                << {stage[g-1].remaining[0], 3'b000};
                            remaining <= stage[g-1].remaining >> 64'd1;
                            close_tag[g] <= close_tag[g-1];
                        end
                    end
                end
            end else begin : transport
                always @(posedge clk) begin
                    if (i_ce) begin
                        valid[g] <= valid[g-1];
                        if (valid[g-1]) begin
                            partial[g] <= partial[g-1];
                            remaining <= stage[g-1].remaining;
                            close_tag[g] <= close_tag[g-1];
                        end
                    end
                end
            end
        end
    endgenerate

    assign out_data = partial[DEPTH-1]
        << {stage[DEPTH-1].remaining, 4'b0000};

    always @(*) begin
        if (window)
            assert (!(full && empty));
    end
endmodule