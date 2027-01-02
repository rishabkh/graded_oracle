module accelerator_jk_control #(
    parameter integer DATA_W = 128,
    parameter integer ROTATE = 8,
    parameter [DATA_W-1:0] BIAS = 128'h9e3779b97f4a7c15d1b54a32d192ed03
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_in_ready,
    input  wire [DATA_W-1:0]     i_j,
    input  wire [DATA_W-1:0]     i_k,
    output reg                   o_valid,
    input  wire                  i_out_ready,
    output wire [DATA_W-1:0]     o_data
);

    // One command updates a persistent accelerator-control mask.
    // J,K = 00: hold; 10: set; 01: clear; 11: toggle.
    reg [DATA_W-1:0] active_mask;
    reg [DATA_W-1:0] inactive_mask;
    reg [DATA_W-1:0] biased_inactive;
    reg [DATA_W-1:0] rotated_bias;

    // Expected response recorded when the command is accepted,
    // using the independently maintained encoded control state.
    reg [DATA_W-1:0] accepted_expected;

    localparam [DATA_W-1:0] INITIAL_BIASED =
        {DATA_W{1'b1}} + BIAS;

    initial begin
        active_mask      = {DATA_W{1'b0}};
        inactive_mask    = {DATA_W{1'b1}};
        biased_inactive  = INITIAL_BIASED;
        rotated_bias     = {INITIAL_BIASED[DATA_W-ROTATE-1:0],
                            INITIAL_BIASED[DATA_W-1:DATA_W-ROTATE]};
        accepted_expected = {DATA_W{1'b0}};
        o_valid           = 1'b0;
    end

    assign o_in_ready = !o_valid;
    assign o_data = active_mask;

    wire accept = i_valid && o_in_ready;
    wire retire = o_valid && i_out_ready;

    wire [DATA_W-1:0] unbiased = biased_inactive - BIAS;
    wire [DATA_W-1:0] unrotated =
        {rotated_bias[ROTATE-1:0], rotated_bias[DATA_W-1:ROTATE]};
    wire [DATA_W-1:0] decoded_inactive = unrotated - BIAS;
    wire [DATA_W-1:0] decoded_active = ~decoded_inactive;

    // Complemented JK state uses interchanged J and K inputs.
    wire [DATA_W-1:0] next_unbiased =
        (i_k & ~unbiased) | (~i_j & unbiased);
    wire [DATA_W-1:0] next_decoded_inactive =
        (i_k & ~decoded_inactive) | (~i_j & decoded_inactive);
    wire [DATA_W-1:0] next_rotated_payload =
        next_decoded_inactive + BIAS;

    always @(posedge clk) begin
        if (accept) begin
            active_mask <=
                (i_j & ~active_mask) | (~i_k & active_mask);
            inactive_mask <=
                (i_k & ~inactive_mask) | (~i_j & inactive_mask);
            biased_inactive <= next_unbiased + BIAS;
            rotated_bias <=
                {next_rotated_payload[DATA_W-ROTATE-1:0],
                 next_rotated_payload[DATA_W-1:DATA_W-ROTATE]};
            accepted_expected <=
                (i_j & ~decoded_active) | (~i_k & decoded_active);
            o_valid <= 1'b1;
        end else if (retire) begin
            o_valid <= 1'b0;
        end
    end

    // Every newly observed response matches the expected value
    // recorded at the earlier command-acceptance edge.
    // Initial o_valid is zero, so the edge guard is false at cycle zero.
    always @(posedge clk)
        if ($rose(o_valid))
            assert (o_data == accepted_expected);

endmodule
