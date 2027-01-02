module shadowed_interval_divider #(
    parameter integer WORD_W = 8,
    parameter [WORD_W-1:0] INITIAL_RATIO = 8'd4
) (
    input  wire                  i_clk,
    input  wire                  i_ce,
    input  wire                  i_ratio_valid,
    output wire                  o_ratio_ready,
    input  wire [WORD_W-1:0]     i_ratio,
    output reg                   o_tick,
    output reg                   o_applied,
    output reg  [WORD_W-1:0]     o_active_ratio,
    output reg  [WORD_W-1:0]     o_period_start,
    output reg  [WORD_W-1:0]     o_elapsed_m1,
    output reg  [WORD_W-1:0]     o_authorized_m1
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};

    // A nonzero ratio is the number of enabled clocks per period.
    // Ratio zero encodes a complete counter revolution: 256 clocks
    // with the default width. All timestamp arithmetic is modulo WORD_W bits.
    reg [WORD_W-1:0] shadow_ratio;
    reg pending;

    // The free-running period timer expires at an absolute deadline.
    // The elapsed monitor and exported origin provide interval telemetry.
    reg [WORD_W-1:0] period_counter;
    reg [WORD_W-1:0] deadline;
    reg [WORD_W-1:0] elapsed;

    // Historical authorization, saved when the current period began.
    reg [WORD_W-1:0] authorized_limit;

    initial begin
        shadow_ratio      = INITIAL_RATIO;
        pending           = 1'b0;
        period_counter    = ZERO;
        deadline          = INITIAL_RATIO - ONE;
        elapsed           = ZERO;
        authorized_limit  = INITIAL_RATIO - ONE;
        o_tick            = 1'b0;
        o_applied         = 1'b0;
        o_active_ratio    = INITIAL_RATIO;
        o_period_start    = ZERO;
        o_elapsed_m1      = ZERO;
        o_authorized_m1   = INITIAL_RATIO - ONE;
    end

    // One outstanding programming request; no pending request is overwritten.
    assign o_ratio_ready = i_ce && !pending;

    // All state freezes when i_ce is low. Strobes are interpreted in
    // this enabled-clock domain. Accepted requests progress to application
    // without requiring another input transaction.
    always @(posedge i_clk) begin
        if (i_ce) begin
            period_counter <= period_counter + ONE;
            o_tick         <= 1'b0;
            o_applied      <= 1'b0;

            if (i_ratio_valid && o_ratio_ready) begin
                shadow_ratio <= i_ratio;
                pending      <= 1'b1;
            end

            if (period_counter == deadline) begin
                o_tick           <= 1'b1;
                o_elapsed_m1     <= elapsed;
                o_authorized_m1  <= authorized_limit;
                o_period_start   <= period_counter + ONE;
                elapsed          <= ZERO;

                if (pending) begin
                    o_active_ratio   <= shadow_ratio;
                    authorized_limit <= shadow_ratio - ONE;
                    deadline         <= period_counter + shadow_ratio;
                    pending          <= 1'b0;
                    o_applied        <= 1'b1;
                end else begin
                    deadline <= period_counter + o_active_ratio;
                end
            end else begin
                elapsed <= elapsed + ONE;
            end
        end
    end

    // A reported boundary must match the authorization saved earlier.
    always @(posedge i_clk)
        if (o_tick)
            assert (o_elapsed_m1 == o_authorized_m1);

    // Reaching the previously authorized elapsed count must coincide
    // with the deadline saved at the beginning of that period.
    always @(posedge i_clk)
        if (elapsed == authorized_limit)
            assert (period_counter == deadline);
endmodule
