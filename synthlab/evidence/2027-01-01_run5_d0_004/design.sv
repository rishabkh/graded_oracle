module fabric_lane_activity_audit #(
    parameter integer WORD_W = 8
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire                  i_checkpoint,
    input  wire [WORD_W-1:0]     i_cpu_req,
    input  wire [WORD_W-1:0]     i_dma_req,
    input  wire [WORD_W-1:0]     i_domain_on,
    input  wire [WORD_W-1:0]     i_wake_allow,
    input  wire [WORD_W-1:0]     i_expected,
    output reg                   o_valid,
    input  wire                  i_ready,
    output reg                   o_is_checkpoint,
    output reg  [WORD_W-1:0]     o_data,
    output reg                   o_match,
    output reg                   o_fault
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};

    // Each bit denotes a fabric lane. CPU or DMA demand must coincide
    // with either an active domain or a wake permission.
    wire [WORD_W-1:0] request_or;
    wire [WORD_W-1:0] permit_or;
    wire [WORD_W-1:0] oa22_grants;
    assign request_or = i_cpu_req | i_dma_req;
    assign permit_or = i_domain_on | i_wake_allow;
    assign oa22_grants = (i_cpu_req | i_dma_req)
                      & (i_domain_on | i_wake_allow);

    // Activity meters accumulate unsigned mask values modulo 2**WORD_W.
    // Thus each lane contributes its binary weight, rather than one bit.
    reg [WORD_W-1:0] cpu_total;
    reg [WORD_W-1:0] dma_total;
    reg [WORD_W-1:0] on_total;
    reg [WORD_W-1:0] wake_total;
    reg [WORD_W-1:0] request_overlap_total;
    reg [WORD_W-1:0] permit_overlap_total;
    reg [WORD_W-1:0] request_total;
    reg [WORD_W-1:0] permit_total;
    reg [WORD_W-1:0] union_total;
    reg [WORD_W-1:0] grant_total;
    reg audit_armed;

    // Independent inclusion-exclusion reconstruction of the grant meter.
    wire [WORD_W-1:0] reconstructed_total;
    assign reconstructed_total = cpu_total + dma_total
                               - request_overlap_total
                               + on_total + wake_total
                               - permit_overlap_total - union_total;

    // One elastic response slot; a consumed response may be replaced.
    assign o_ready = !o_valid || i_ready;

    initial begin
        cpu_total = ZERO;
        dma_total = ZERO;
        on_total = ZERO;
        wake_total = ZERO;
        request_overlap_total = ZERO;
        permit_overlap_total = ZERO;
        request_total = ZERO;
        permit_total = ZERO;
        union_total = ZERO;
        grant_total = ZERO;
        audit_armed = 1'b0;
        o_valid = 1'b0;
        o_is_checkpoint = 1'b0;
        o_data = ZERO;
        o_match = 1'b0;
        o_fault = 1'b0;
    end

    // Data transactions return the OA22 lane mask and update all meters.
    // Checkpoints return the preexisting grant meter without updating it.
    // Their first acceptance is event Q, permanently arming the audit.
    always @(posedge clk) begin
        if (o_valid && i_ready)
            o_valid <= 1'b0;

        if (i_valid && o_ready) begin
            o_valid <= 1'b1;
            o_is_checkpoint <= i_checkpoint;

            if (i_checkpoint) begin
                audit_armed <= 1'b1;
                o_data <= grant_total;
                o_match <= (grant_total == i_expected);
                o_fault <= (reconstructed_total != i_expected);
            end else begin
                o_data <= oa22_grants;
                o_match <= 1'b0;
                o_fault <= 1'b0;
                cpu_total <= cpu_total + i_cpu_req;
                dma_total <= dma_total + i_dma_req;
                on_total <= on_total + i_domain_on;
                wake_total <= wake_total + i_wake_allow;
                request_overlap_total <= request_overlap_total
                                       + (i_cpu_req & i_dma_req);
                permit_overlap_total <= permit_overlap_total
                                      + (i_domain_on & i_wake_allow);
                request_total <= request_total + request_or;
                permit_total <= permit_total + permit_or;
                union_total <= union_total + (request_or | permit_or);
                grant_total <= grant_total + oa22_grants;
            end
        end
    end

    // A checkpoint cannot simultaneously match and report a mismatch.
    always @(posedge clk)
        if (audit_armed && o_valid && o_is_checkpoint)
            assert (!(o_match && o_fault));
endmodule
