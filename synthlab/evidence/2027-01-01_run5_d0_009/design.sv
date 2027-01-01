module scoped_tdm_sampler #(
    parameter integer WORD_W = 16,
    parameter integer DEPTH = 8
) (
    input  wire                         clk,
    input  wire                         i_ce,
    input  wire [DEPTH-1:0]             i_valid,
    output wire [DEPTH-1:0]             o_ready,
    input  wire [DEPTH*WORD_W-1:0]      i_samples,
    input  wire                         i_cfg_valid,
    output wire                         o_cfg_ready,
    input  wire [WORD_W-1:0]            i_slot_count,
    input  wire                         i_cfg_begin,
    input  wire                         i_cfg_end,
    output wire                         o_valid,
    input  wire                         i_ready,
    output reg  [WORD_W-1:0]            o_sample,
    output wire [WORD_W-1:0]            o_queued
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(16'd1);
    localparam [WORD_W-1:0] CHANNELS = WORD_W'(DEPTH);

    // Independent channel mailboxes for rolling sample values. Each mailbox
    // retains the previous accepted baseline and the new modular delta.
    reg [WORD_W-1:0] baseline        [0:DEPTH-1];
    reg [WORD_W-1:0] sample_delta    [0:DEPTH-1];
    reg [WORD_W-1:0] accepted_sample [0:DEPTH-1];
    reg [DEPTH-1:0] pending;
    reg [WORD_W-1:0] queued_count;

    // Slots visit channels 0 through slot_count-1 in repeating order.
    reg [WORD_W-1:0] slot;
    reg [WORD_W-1:0] slot_count;

    reg out_full;
    reg [WORD_W-1:0] delivered_shadow;
    reg window_active;

    wire config_legal;
    wire cfg_fire;
    wire output_space;
    wire issue;
    wire [DEPTH-1:0] take;
    reg [WORD_W-1:0] push_count;

    assign config_legal = (i_slot_count >= ONE)
                       && (i_slot_count <= CHANNELS);

    // Programming completes on this handshake. A schedule can change only
    // after all samples, including the registered output, have drained.
    assign o_cfg_ready = i_ce && config_legal
                      && (queued_count == ZERO) && !out_full;
    assign cfg_fire = i_cfg_valid && o_cfg_ready;

    // The clock-enable pauses both state and interface transfers.
    assign o_valid = i_ce && out_full;
    assign o_queued = queued_count;
    assign output_space = !out_full || i_ready;
    assign issue = i_ce && !cfg_fire && output_space && pending[slot];

    generate
        for (genvar g = 0; g < DEPTH; g = g + 1) begin : channel_handshake
            assign o_ready[g] = i_ce && !cfg_fire
                              && (WORD_W'(g) < slot_count)
                              && !pending[g];
            assign take[g] = i_valid[g] && o_ready[g];
        end
    endgenerate

    // Count newly accepted events, not the population of stored valid bits.
    always @(*) begin
        push_count = ZERO;
        for (integer n = 0; n < DEPTH; n = n + 1)
            if (take[n])
                push_count = push_count + ONE;
    end

    initial begin
        pending = {DEPTH{1'b0}};
        queued_count = ZERO;
        slot = ZERO;
        slot_count = CHANNELS;
        out_full = 1'b0;
        o_sample = ZERO;
        delivered_shadow = ZERO;
        window_active = 1'b0;
        for (integer n = 0; n < DEPTH; n = n + 1) begin
            baseline[n] = ZERO;
            sample_delta[n] = ZERO;
            accepted_sample[n] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (out_full && i_ready)
                out_full <= 1'b0;

            if (cfg_fire) begin
                slot_count <= i_slot_count;
                slot <= ZERO;

                // Q: an accepted begin-tagged schedule write.
                // R: an accepted end-tagged schedule write; closing wins ties.
                // These events occur only with an empty registered output.
                if (i_cfg_end)
                    window_active <= 1'b0;
                else if (i_cfg_begin)
                    window_active <= 1'b1;
            end else if (output_space) begin
                if (slot == (slot_count - ONE))
                    slot <= ZERO;
                else
                    slot <= slot + ONE;
            end

            if (issue) begin
                o_sample <= baseline[slot] + sample_delta[slot];
                delivered_shadow <= accepted_sample[slot];
                out_full <= 1'b1;
                pending[slot] <= 1'b0;
            end

            for (integer n = 0; n < DEPTH; n = n + 1) begin
                if (take[n]) begin
                    baseline[n] <= accepted_sample[n];
                    sample_delta[n] <= i_samples[n*WORD_W +: WORD_W]
                                     - accepted_sample[n];
                    // Acceptance history: this value predates its emission.
                    accepted_sample[n] <= i_samples[n*WORD_W +: WORD_W];
                    pending[n] <= 1'b1;
                end
            end

            queued_count <= queued_count + push_count - (issue ? ONE : ZERO);
        end
    end

    // A held output, including during a pause, must reproduce the sample
    // recorded at its earlier channel-acceptance event within the scope.
    assert property (!(window_active && out_full)
                     || (o_sample == delivered_shadow));
endmodule
