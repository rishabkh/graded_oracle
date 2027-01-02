module benchmark_micropipeline #(
    parameter integer STAGES = 8,
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] BASE_STRIDE = 64'd64
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  in_valid,
    input  wire [WORD_W-1:0]     in_offset,
    output wire                  in_ready,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [WORD_W-1:0]     out_addr,
    output reg  [WORD_W-1:0]     retired_addr
);

    // Event-step RTL model of a two-phase Muller micropipeline.
    // Each enabled clock evaluates the local C-elements and captures
    // the bundled data at stages whose request/acknowledge phase changes.
    // There is no centralized occupancy controller or read/write pointer.
    //
    // An accepted command denotes issue_base + in_offset, modulo WORD_W.
    // The base advances once per acceptance. The shadow records that
    // earlier accepted address, independently of its base/offset encoding.

    reg [STAGES-1:0] phase;
    reg sink_ack;
    reg [(STAGES*WORD_W)-1:0] offset_latch;
    reg [(STAGES*WORD_W)-1:0] base_latch;
    reg [(STAGES*WORD_W)-1:0] accepted_shadow;
    reg [WORD_W-1:0] issue_base;
    reg pv;
    reg before_boundary;

    wire [STAGES-1:0] full;
    wire [STAGES-1:0] next_phase;
    wire [STAGES-1:0] latch_event;
    wire source_req;
    wire accept;
    wire out_fire;

    initial begin
        phase = {STAGES{1'b0}};
        sink_ack = 1'b0;
        offset_latch = {(STAGES*WORD_W){1'b0}};
        base_latch = {(STAGES*WORD_W){1'b0}};
        accepted_shadow = {(STAGES*WORD_W){1'b0}};
        issue_base = {WORD_W{1'b0}};
        retired_addr = {WORD_W{1'b0}};
        pv = 1'b0;
        before_boundary = 1'b1;
    end

    // A valid/ready adapter presents a pending request in the opposite
    // phase. C-element zero accepts it only when its data latch is empty.
    assign source_req = phase[0] ^ in_valid;
    assign in_ready = i_ce && !full[0];
    assign accept = in_valid && in_ready;

    assign out_valid = full[STAGES-1];
    assign out_addr = offset_latch[(STAGES-1)*WORD_W +: WORD_W]
                    + base_latch[(STAGES-1)*WORD_W +: WORD_W];
    assign out_fire = i_ce && out_valid && out_ready;

    genvar s;
    generate
        for (s = 0; s < STAGES; s = s + 1) begin : stage
            wire upstream_req;
            wire downstream_ack;

            if (s == 0) begin : source_link
                assign upstream_req = source_req;
            end else begin : previous_link
                assign upstream_req = phase[s-1];
            end

            if (s == STAGES-1) begin : sink_link
                assign downstream_ack = sink_ack;
            end else begin : following_link
                assign downstream_ack = phase[s+1];
            end

            // Muller C(upstream_req, !downstream_ack):
            // equal inputs set/clear the phase; unequal inputs retain it.
            // This phase is both the outgoing request and incoming ack.
            assign next_phase[s] =
                (upstream_req && !downstream_ack) ||
                (phase[s] && (upstream_req || !downstream_ack));
            assign latch_event[s] = next_phase[s] ^ phase[s];
            assign full[s] = phase[s] ^ downstream_ack;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    phase[s] <= 1'b0;
                else if (i_ce)
                    phase[s] <= next_phase[s];
            end

            if (s == 0) begin : first_latch
                always @(posedge clk or negedge rst_n) begin
                    if (!rst_n) begin
                        offset_latch[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                        base_latch[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                        accepted_shadow[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                    end else if (i_ce && latch_event[s]) begin
                        offset_latch[s*WORD_W +: WORD_W] <= in_offset;
                        base_latch[s*WORD_W +: WORD_W] <= issue_base;
                        accepted_shadow[s*WORD_W +: WORD_W] <= in_offset + issue_base;
                    end
                end
            end else begin : relay_latch
                always @(posedge clk or negedge rst_n) begin
                    if (!rst_n) begin
                        offset_latch[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                        base_latch[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                        accepted_shadow[s*WORD_W +: WORD_W] <= {WORD_W{1'b0}};
                    end else if (i_ce && latch_event[s]) begin
                        offset_latch[s*WORD_W +: WORD_W] <=
                            offset_latch[(s-1)*WORD_W +: WORD_W];
                        base_latch[s*WORD_W +: WORD_W] <=
                            base_latch[(s-1)*WORD_W +: WORD_W];
                        accepted_shadow[s*WORD_W +: WORD_W] <=
                            accepted_shadow[(s-1)*WORD_W +: WORD_W];
                    end
                end
            end
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sink_ack <= 1'b0;
            issue_base <= {WORD_W{1'b0}};
            retired_addr <= {WORD_W{1'b0}};
            pv <= 1'b0;
            before_boundary <= 1'b1;
        end else if (i_ce) begin
            pv <= 1'b1;
            if (accept)
                issue_base <= issue_base + BASE_STRIDE;
            if (out_fire) begin
                sink_ack <= phase[STAGES-1];
                retired_addr <= out_addr;
                // Scope ends permanently at the first high-region retirement.
                if (out_addr[WORD_W-1])
                    before_boundary <= 1'b0;
            end
        end
    end

    // Before the first high-region retirement, a retirement observed in
    // the previous cycle must match the address recorded upon acceptance.
    always @(posedge clk)
        if (pv && before_boundary && $past(out_fire))
            assert (retired_addr ==
                    $past(accepted_shadow[(STAGES-1)*WORD_W +: WORD_W]));

endmodule
