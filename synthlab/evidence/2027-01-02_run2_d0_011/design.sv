module level_irq_watchdog #(
    parameter integer CHANNELS = 4,
    parameter integer COUNT_WIDTH = 32,
    parameter [COUNT_WIDTH-1:0] RESPONSE_CYCLES = 32'd4
) (
    input  wire                    clk,
    input  wire                    i_ce,
    input  wire [CHANNELS-1:0]     irq_level,
    input  wire [CHANNELS-1:0]     irq_polarity,
    output wire [CHANNELS-1:0]     controller_irq,
    output wire [CHANNELS-1:0]     outstanding
);
    localparam [COUNT_WIDTH-1:0] ZERO = {COUNT_WIDTH{1'b0}};
    localparam [COUNT_WIDTH-1:0] ONE = {{(COUNT_WIDTH-1){1'b0}}, 1'b1};
    localparam [COUNT_WIDTH-1:0] RELOAD =
        (RESPONSE_CYCLES == ZERO) ? ONE : RESPONSE_CYCLES;

    reg [CHANNELS-1:0] polarity_select;
    reg [CHANNELS-1:0] sampled_level;
    reg armed;

    reg [COUNT_WIDTH-1:0] accepted_count  [0:CHANNELS-1];
    reg [COUNT_WIDTH-1:0] delivered_count [0:CHANNELS-1];
    reg [COUNT_WIDTH-1:0] remaining       [0:CHANNELS-1];

    wire [CHANNELS-1:0] incoming_active;
    wire [CHANNELS-1:0] deadline_ok;

    // A polarity bit of one selects active-high operation.
    assign incoming_active = ~(irq_level ^ irq_polarity);
    assign controller_irq = ~(sampled_level ^ polarity_select);

    genvar g;
    generate
        for (g = 0; g < CHANNELS; g = g + 1) begin : channel_status
            assign outstanding[g] =
                (accepted_count[g] != delivered_count[g]);
            assign deadline_ok[g] =
                !outstanding[g] || (remaining[g] != ZERO);
        end
    endgenerate

    integer init_channel;
    initial begin
        polarity_select = {CHANNELS{1'b1}};
        sampled_level = {CHANNELS{1'b0}};
        armed = 1'b0;
        for (init_channel = 0; init_channel < CHANNELS;
             init_channel = init_channel + 1) begin
            accepted_count[init_channel] = ZERO;
            delivered_count[init_channel] = ZERO;
            remaining[init_channel] = ZERO;
        end
    end

    // Every enabled edge samples every line, without backpressure.
    // An asserted sample is presented by the registered gate and is
    // observed by the controller at the next enabled edge. Continuous
    // assertion therefore produces continuous controller assertion.
    // Accounting counters wrap modulo their declared width.
    integer channel;
    always @(posedge clk) begin
        if (i_ce) begin
            sampled_level <= irq_level;
            polarity_select <= irq_polarity;

            // Q: the first enabled sample containing an active interrupt.
            // The after-Q scope remains armed permanently.
            if (|incoming_active)
                armed <= 1'b1;

            for (channel = 0; channel < CHANNELS;
                 channel = channel + 1) begin
                if (incoming_active[channel])
                    accepted_count[channel] <= accepted_count[channel] + ONE;

                if (controller_irq[channel])
                    delivered_count[channel] <= delivered_count[channel] + ONE;

                // Budgets count enabled cycles. A new sample receives a
                // fresh budget while the previous sample is observed.
                if (incoming_active[channel])
                    remaining[channel] <= RELOAD;
                else if (outstanding[channel] && remaining[channel] != ZERO)
                    remaining[channel] <= remaining[channel] - ONE;
                else
                    remaining[channel] <= ZERO;
            end
        end
    end

    assert property (!armed || (&deadline_ok));
endmodule
