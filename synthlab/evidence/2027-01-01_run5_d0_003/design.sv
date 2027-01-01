module traced_unified_prf #(
    parameter integer ENTRIES = 16,
    parameter integer DATA_BITS = 16,
    parameter integer COUNT_BITS = 16
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_valid,
    output wire o_ready,
    input  wire [$clog2(ENTRIES/2)-1:0] i_src0,
    input  wire [$clog2(ENTRIES/2)-1:0] i_src1,
    input  wire [$clog2(ENTRIES/2)-1:0] i_dst,
    input  wire [DATA_BITS-1:0] i_bias0,
    input  wire [DATA_BITS-1:0] i_bias1,
    input  wire i_trace_stop,
    output wire o_valid,
    input  wire i_out_ready,
    output reg  [DATA_BITS-1:0] o_result,
    output reg  [DATA_BITS-1:0] o_src0,
    output reg  [DATA_BITS-1:0] o_src1,
    output reg  [DATA_BITS-1:0] o_bias0,
    output reg  [DATA_BITS-1:0] o_bias1,
    output reg  [$clog2(ENTRIES)-1:0] o_tag
);
    // ENTRIES is a power of two, at least four. Each architectural
    // register owns two physical tags: one committed and one spare.
    // This specialization permits one speculative instruction at a time.
    localparam integer ARCH_REGS = ENTRIES / 32'd2;
    localparam integer TAG_BITS = $clog2(ENTRIES);
    localparam [COUNT_BITS-1:0] ARCH_COUNT = ARCH_REGS;
    localparam [COUNT_BITS-1:0] COUNT_ONE = 16'd1;
    localparam [1:0] PH_IDLE = 2'd0;
    localparam [1:0] PH_EXEC = 2'd1;
    localparam [1:0] PH_COMMIT = 2'd2;

    // Unified committed/speculative storage: two read ports and one
    // execution write port. Wakeup reads the per-physical-entry ready bits.
    reg [DATA_BITS-1:0] prf [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [ENTRIES-1:0] ready_bits;
    reg [ARCH_REGS-1:0] bank_map;
    reg [COUNT_BITS-1:0] live_count;
    reg [1:0] phase;
    reg [TAG_BITS-1:0] dest_tag;

    // Parallel first-level adders feed the execution operands. The trace
    // retains the unmodified source values and both displacements.
    reg [DATA_BITS-1:0] term0;
    reg [DATA_BITS-1:0] term1;
    reg [DATA_BITS-1:0] trace_src0;
    reg [DATA_BITS-1:0] trace_src1;
    reg [DATA_BITS-1:0] trace_bias0;
    reg [DATA_BITS-1:0] trace_bias1;
    reg result_valid;
    reg before_trace_stop;

    wire [TAG_BITS-1:0] src0_tag;
    wire [TAG_BITS-1:0] src1_tag;
    wire [TAG_BITS-1:0] allocation_tag;
    wire [TAG_BITS-1:0] previous_tag;
    wire [DATA_BITS-1:0] read_data0;
    wire [DATA_BITS-1:0] read_data1;
    wire source0_awake;
    wire source1_awake;

    assign src0_tag = {i_src0, bank_map[i_src0]};
    assign src1_tag = {i_src1, bank_map[i_src1]};
    assign allocation_tag = {i_dst, ~bank_map[i_dst]};
    assign previous_tag = {dest_tag[TAG_BITS-1:1], ~dest_tag[0]};
    assign read_data0 = prf[src0_tag];
    assign read_data1 = prf[src1_tag];
    assign source0_awake = valid_bits[src0_tag] && ready_bits[src0_tag];
    assign source1_awake = valid_bits[src1_tag] && ready_bits[src1_tag];

    assign o_ready = i_ce && (phase == PH_IDLE) && !result_valid &&
                     source0_awake && source1_awake &&
                     !valid_bits[allocation_tag];
    // Both interfaces transfer only on enabled edges. Gating valid also
    // prevents the receiver from consuming a frozen packet repeatedly.
    assign o_valid = i_ce && result_valid;

    integer entry;
    initial begin
        for (entry = 32'd0; entry < ENTRIES; entry = entry + 32'd1) begin
            prf[entry] = {DATA_BITS{1'b0}};
            valid_bits[entry] = ((entry % 32'd2) == 32'd0);
            ready_bits[entry] = ((entry % 32'd2) == 32'd0);
        end
        bank_map = {ARCH_REGS{1'b0}};
        live_count = ARCH_COUNT;
        phase = PH_IDLE;
        dest_tag = {TAG_BITS{1'b0}};
        term0 = {DATA_BITS{1'b0}};
        term1 = {DATA_BITS{1'b0}};
        trace_src0 = {DATA_BITS{1'b0}};
        trace_src1 = {DATA_BITS{1'b0}};
        trace_bias0 = {DATA_BITS{1'b0}};
        trace_bias1 = {DATA_BITS{1'b0}};
        result_valid = 1'b0;
        before_trace_stop = 1'b1;
        o_result = {DATA_BITS{1'b0}};
        o_src0 = {DATA_BITS{1'b0}};
        o_src1 = {DATA_BITS{1'b0}};
        o_bias0 = {DATA_BITS{1'b0}};
        o_bias1 = {DATA_BITS{1'b0}};
        o_tag = {TAG_BITS{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_trace_stop)
                before_trace_stop <= 1'b0;

            if (result_valid && i_out_ready)
                result_valid <= 1'b0;

            case (phase)
                PH_IDLE: begin
                    if (i_valid && o_ready) begin
                        dest_tag <= allocation_tag;
                        valid_bits[allocation_tag] <= 1'b1;
                        ready_bits[allocation_tag] <= 1'b0;
                        live_count <= live_count + COUNT_ONE;
                        term0 <= read_data0 + i_bias0;
                        term1 <= read_data1 + i_bias1;
                        trace_src0 <= read_data0;
                        trace_src1 <= read_data1;
                        trace_bias0 <= i_bias0;
                        trace_bias1 <= i_bias1;
                        phase <= PH_EXEC;
                    end
                end
                PH_EXEC: begin
                    // Autonomous writeback; no further request is needed.
                    prf[dest_tag] <= term0 + term1;
                    ready_bits[dest_tag] <= 1'b1;
                    phase <= PH_COMMIT;
                end
                PH_COMMIT: begin
                    if (!result_valid || i_out_ready) begin
                        // Publish the speculative value and its trace,
                        // then switch the committed mapping and free the
                        // previous committed physical register.
                        o_result <= prf[dest_tag];
                        o_src0 <= trace_src0;
                        o_src1 <= trace_src1;
                        o_bias0 <= trace_bias0;
                        o_bias1 <= trace_bias1;
                        o_tag <= dest_tag;
                        result_valid <= 1'b1;
                        bank_map[dest_tag[TAG_BITS-1:1]] <= dest_tag[0];
                        valid_bits[previous_tag] <= 1'b0;
                        ready_bits[previous_tag] <= 1'b0;
                        live_count <= live_count - COUNT_ONE;
                        phase <= PH_IDLE;
                    end
                end
                default: begin end
            endcase
        end
    end

    // Universality over trace packets, before the first sampled stop event.
    // All additions have DATA_BITS-wide modular arithmetic.
    always @(posedge clk)
        assert ((!before_trace_stop) || (!result_valid) ||
                (o_result == ((o_src0 + o_bias0) + (o_src1 + o_bias1))));
endmodule
