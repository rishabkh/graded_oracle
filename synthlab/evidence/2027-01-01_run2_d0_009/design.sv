module optical_sum_monitor #(
    parameter integer WORD_W = 32'd32,
    parameter integer TAPS   = 32'd4
) (
    input  wire                       clk,
    input  wire                       i_ce,
    input  wire                       i_lock_acquired,
    input  wire [TAPS*WORD_W-1:0]     i_phase_taps,
    input  wire [TAPS*WORD_W-1:0]     i_quad_taps,
    input  wire [TAPS*WORD_W-1:0]     i_power_taps,
    output reg  [WORD_W-1:0]          sum_sample,
    output reg  [WORD_W-1:0]          audit_sample
);
    // TAPS >= 2. Each enabled edge samples one complete parallel tuple.
    // This is a continuously sampled datapath, with no request handshake.
    // Arithmetic wraps modulo the data-word width.
    wire [WORD_W-1:0] phase_tree [1:2*TAPS-1];
    wire [WORD_W-1:0] quad_tree  [1:2*TAPS-1];
    wire [WORD_W-1:0] power_tree [1:2*TAPS-1];

    genvar leaf;
    generate
        for (leaf = 0; leaf < TAPS; leaf = leaf + 1) begin : g_leaves
            assign phase_tree[TAPS+leaf] = i_phase_taps[leaf*WORD_W +: WORD_W];
            assign quad_tree[TAPS+leaf]  = i_quad_taps[leaf*WORD_W +: WORD_W];
            assign power_tree[TAPS+leaf] = i_power_taps[leaf*WORD_W +: WORD_W];
        end
    endgenerate

    genvar node;
    generate
        for (node = 1; node < TAPS; node = node + 1) begin : g_adders
            assign phase_tree[node] = phase_tree[2*node] + phase_tree[2*node+1];
            assign quad_tree[node]  = quad_tree[2*node]  + quad_tree[2*node+1];
            assign power_tree[node] = power_tree[2*node] + power_tree[2*node+1];
        end
    endgenerate

    // Registered bank roots and separately retained penultimate tree nodes.
    reg [WORD_W-1:0] phase_sum, phase_lo, phase_hi;
    reg [WORD_W-1:0] quad_sum,  quad_lo,  quad_hi;
    reg [WORD_W-1:0] power_sum, power_lo, power_hi;
    reg before_lock;

    wire [WORD_W-1:0] root_phase_quad = phase_sum + quad_sum;
    wire [WORD_W-1:0] root_total = root_phase_quad + power_sum;

    wire [WORD_W-1:0] rebuilt_phase = phase_lo + phase_hi;
    wire [WORD_W-1:0] rebuilt_quad  = quad_lo + quad_hi;
    wire [WORD_W-1:0] rebuilt_power = power_lo + power_hi;
    wire [WORD_W-1:0] audit_phase_quad = rebuilt_phase + rebuilt_quad;
    wire [WORD_W-1:0] audit_total = audit_phase_quad + rebuilt_power;

    initial begin
        phase_sum   = {WORD_W{1'b0}};
        phase_lo    = {WORD_W{1'b0}};
        phase_hi    = {WORD_W{1'b0}};
        quad_sum    = {WORD_W{1'b0}};
        quad_lo     = {WORD_W{1'b0}};
        quad_hi     = {WORD_W{1'b0}};
        power_sum   = {WORD_W{1'b0}};
        power_lo    = {WORD_W{1'b0}};
        power_hi    = {WORD_W{1'b0}};
        sum_sample  = {WORD_W{1'b0}};
        audit_sample = {WORD_W{1'b0}};
        before_lock = 1'b1;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            phase_sum <= phase_tree[1];
            phase_lo  <= phase_tree[2];
            phase_hi  <= phase_tree[3];
            quad_sum  <= quad_tree[1];
            quad_lo   <= quad_tree[2];
            quad_hi   <= quad_tree[3];
            power_sum <= power_tree[1];
            power_lo  <= power_tree[2];
            power_hi  <= power_tree[3];

            // Advance every enabled cycle, independently of subsequent data.
            sum_sample   <= root_total;
            audit_sample <= audit_total;

            // The scope ends permanently at the first enabled lock event.
            if (i_lock_acquired)
                before_lock <= 1'b0;
        end
    end

    always @(*) begin
        if (before_lock)
            assert (sum_sample == audit_sample);
    end
endmodule
