module ldpc_variable_node64 #(
    parameter logic [63:0] NODES = 64'd2
) (
    input  wire               clk,
    input  wire               i_ce,
    input  wire               i_valid,
    output wire               o_in_ready,
    input  wire signed [63:0] i_channel_llr,
    input  wire signed [63:0] i_check_a,
    input  wire signed [63:0] i_check_b,
    output wire               o_valid,
    input  wire               i_out_ready,
    output wire [63:0]        o_node,
    output logic signed [63:0] o_belief,
    output wire               o_hard_decision
);

    typedef enum logic [2:0] {
        IDLE      = 3'd0,
        ACCUM_A   = 3'd1,
        ACCUM_B   = 3'd2,
        STORE_LLR = 3'd3,
        READ_LLR  = 3'd4,
        PRESENT   = 3'd5
    } state_t;

    state_t state;
    logic [63:0] node_idx;
    logic signed [63:0] channel_llr [0:NODES-64'd1];
    logic signed [63:0] check_a     [0:NODES-64'd1];
    logic signed [63:0] check_b     [0:NODES-64'd1];
    logic signed [63:0] llr_mem     [0:NODES-64'd1];
    logic signed [63:0] partial_sum;
    logic signed [63:0] posterior;
    logic window;
    logic pv;
    integer j;

    initial begin
        state       = IDLE;
        node_idx    = 64'd0;
        partial_sum = 64'sd0;
        posterior   = 64'sd0;
        o_belief    = 64'sd0;
        window      = 1'b0;
        pv          = 1'b0;
        for (j = 32'd0; j < NODES; j = j + 32'd1) begin
            channel_llr[j] = 64'sd0;
            check_a[j]     = 64'sd0;
            check_b[j]     = 64'sd0;
            llr_mem[j]     = 64'sd0;
        end
    end

    // Both interfaces qualify transfers with the global clock enable.
    assign o_in_ready = i_ce && (state == IDLE);
    assign o_valid = i_ce && window;
    assign o_node = node_idx;
    assign o_hard_decision = o_belief[63];

    // Each accepted bundle updates the next node in round-robin order.
    // LLR additions use signed, wrapping 64-bit arithmetic.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            case (state)
                IDLE: begin
                    if (i_valid) begin
                        channel_llr[node_idx] <= i_channel_llr;
                        check_a[node_idx] <= i_check_a;
                        check_b[node_idx] <= i_check_b;
                        state <= ACCUM_A;
                    end
                end

                ACCUM_A: begin
                    partial_sum <= channel_llr[node_idx] + check_a[node_idx];
                    state <= ACCUM_B;
                end

                ACCUM_B: begin
                    posterior <= partial_sum + check_b[node_idx];
                    state <= STORE_LLR;
                end

                STORE_LLR: begin
                    llr_mem[node_idx] <= posterior;
                    state <= READ_LLR;
                end

                READ_LLR: begin
                    o_belief <= llr_mem[node_idx];
                    window <= 1'b1;
                    state <= PRESENT;
                end

                PRESENT: begin
                    o_belief <= llr_mem[node_idx];
                    if (i_out_ready) begin
                        window <= 1'b0;
                        state <= IDLE;
                        if (node_idx == NODES - 64'd1)
                            node_idx <= 64'd0;
                        else
                            node_idx <= node_idx + 64'd1;
                    end
                end

                default: begin
                    state <= IDLE;
                    window <= 1'b0;
                end
            endcase
        end
    end

    // The latched window opens on readback and closes on output acceptance.
    // During that window, the belief matches the previous cycle's node inputs.
    always @(posedge clk) begin
        if (pv && window)
            assert (o_belief == $past(channel_llr[node_idx]
                                    + check_a[node_idx]
                                    + check_b[node_idx]));
    end

endmodule
