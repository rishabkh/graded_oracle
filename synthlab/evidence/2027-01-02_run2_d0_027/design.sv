module feature_router_fault_status #(
    parameter integer NUM_LINKS = 2,
    parameter integer WORD_W = 64
) (
    input  wire                          clk,
    input  wire                          rst_n,
    input  wire                          ce,
    input  wire [NUM_LINKS-1:0]          error_valid,
    output wire [NUM_LINKS-1:0]          error_ready,
    input  wire [NUM_LINKS-1:0]          repair_valid,
    output wire [NUM_LINKS-1:0]          repair_ready,
    input  wire [NUM_LINKS-1:0]          route_candidates,
    output wire [NUM_LINKS-1:0]          route_eligible,
    output wire [NUM_LINKS-1:0]          o_fault_bits,
    output wire [WORD_W-1:0]             o_disabled_count,
    output wire [NUM_LINKS*WORD_W-1:0]   o_error_events
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] LINK_LIMIT = NUM_LINKS;

    reg [NUM_LINKS-1:0] fault_bits;
    reg [WORD_W-1:0] error_events [0:NUM_LINKS-1];
    reg [WORD_W-1:0] retired_events [0:NUM_LINKS-1];
    reg [WORD_W-1:0] disabled_count;
    reg armed;
    reg past_valid;

    wire [WORD_W-1:0] pending_sum [0:NUM_LINKS];
    assign pending_sum[0] = ZERO;

    // Routing is a combinational query, not a buffered packet interface.
    assign route_eligible = route_candidates & ~fault_bits;
    assign o_fault_bits = fault_bits;
    assign o_disabled_count = disabled_count;
    assign error_ready = {NUM_LINKS{ce && rst_n}};

    genvar g;
    generate
        for (g = 0; g < NUM_LINKS; g = g + 1) begin : link_status
            wire newly_disabled;
            wire newly_repaired;
            wire [WORD_W-1:0] projected_pending;

            assign newly_disabled = error_valid[g] && !fault_bits[g];
            assign newly_repaired = !error_valid[g] && repair_valid[g]
                                    && fault_bits[g];
            assign repair_ready[g] = ce && rst_n && !error_valid[g];
            assign o_error_events[g*WORD_W +: WORD_W] = error_events[g];

            assign projected_pending =
                (error_events[g] - retired_events[g])
                + (newly_disabled ? ONE : ZERO)
                - (newly_repaired ? ONE : ZERO);
            assign pending_sum[g+1] = pending_sum[g] + projected_pending;

            initial begin
                fault_bits[g] = 1'b0;
                error_events[g] = ZERO;
                retired_events[g] = ZERO;
            end

            // A repeated error is counted and immediately coalesced into
            // the existing fault. Repair retires its outstanding event.
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    fault_bits[g] <= 1'b0;
                    error_events[g] <= ZERO;
                    retired_events[g] <= ZERO;
                end else if (ce) begin
                    if (error_valid[g]) begin
                        error_events[g] <= error_events[g] + ONE;
                        fault_bits[g] <= 1'b1;
                        if (fault_bits[g])
                            retired_events[g] <= retired_events[g] + ONE;
                    end else if (repair_valid[g]) begin
                        fault_bits[g] <= 1'b0;
                        if (fault_bits[g])
                            retired_events[g] <= retired_events[g] + ONE;
                    end
                end
            end
        end
    endgenerate

    initial begin
        disabled_count = ZERO;
        armed = 1'b0;
        past_valid = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            disabled_count <= ZERO;
            armed <= 1'b0;
            past_valid <= 1'b0;
        end else if (ce) begin
            disabled_count <= pending_sum[NUM_LINKS];
            past_valid <= 1'b1;
            // Q: acceptance of the first error report.
            if (|error_valid)
                armed <= 1'b1;
        end
    end

    // After Q: bounded disabled-link occupancy, with no occupancy change
    // whenever the fault-mask guard has not changed.
    always @(posedge clk) begin
        if (past_valid && armed)
            assert ((disabled_count <= LINK_LIMIT) &&
                    (!$stable(fault_bits) || $stable(disabled_count)));
    end
endmodule
