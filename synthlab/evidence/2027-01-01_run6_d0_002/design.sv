module retire_epoch_timer #(
    parameter integer WORD_BITS = 64,
    parameter [WORD_BITS-1:0] INITIAL_PERIOD = 64'd6
) (
    input  wire                     clk,
    input  wire                     enable,
    input  wire                     scope_open,
    input  wire                     scope_close,
    input  wire [WORD_BITS-1:0]     preload_period,
    input  wire [WORD_BITS-1:0]     preload_compare,
    output reg  [WORD_BITS-1:0]     active_count,
    output reg  [WORD_BITS-1:0]     active_period,
    output reg  [WORD_BITS-1:0]     active_compare,
    output reg                      update_pending,
    output reg                      stage_event,
    output reg                      update_done
);
    localparam [WORD_BITS-1:0] ZERO = {WORD_BITS{1'b0}};
    localparam [WORD_BITS-1:0] ONE = {{(WORD_BITS-1){1'b0}}, 1'b1};
    localparam [WORD_BITS-1:0] START_PERIOD =
        (INITIAL_PERIOD == ZERO) ? ONE : INITIAL_PERIOD;

    reg [WORD_BITS-1:0] shadow_period;
    reg [WORD_BITS-1:0] shadow_compare;
    reg [WORD_BITS-1:0] countdown;
    reg [WORD_BITS-1:0] request_age;
    reg [WORD_BITS-1:0] request_span;
    reg window;
    reg pv;

    // These are continuously presented configuration buses, not commands.
    // The internal compare event samples both buses exactly once per epoch.
    wire [WORD_BITS-1:0] normalized_period =
        (preload_period == ZERO) ? ONE : preload_period;
    wire [WORD_BITS-1:0] normalized_compare =
        (preload_compare < normalized_period) ? preload_compare :
                                              normalized_period - ONE;

    initial begin
        active_count   = ZERO;
        active_period  = START_PERIOD;
        active_compare = ZERO;
        shadow_period  = START_PERIOD;
        shadow_compare = ZERO;
        update_pending = 1'b0;
        countdown      = ZERO;
        request_age    = ZERO;
        request_span   = ZERO;
        stage_event    = 1'b0;
        update_done    = 1'b0;
        window         = 1'b0;
        pv             = 1'b0;
    end

    // All progress, including event strobes and checker state, pauses when
    // enable is low. Response deadlines are measured in enabled timer ticks.
    always @(posedge clk) begin
        if (enable) begin
            pv          <= 1'b1;
            stage_event <= 1'b0;
            update_done <= 1'b0;

            if (scope_close)
                window <= 1'b0;
            else if (scope_open)
                window <= 1'b1;

            if (active_count == active_period) begin
                active_count <= ZERO;

                // Only this update event transfers preloads to active state.
                if (update_pending) begin
                    active_period  <= shadow_period;
                    active_compare <= shadow_compare;
                    update_pending <= 1'b0;
                    update_done    <= 1'b1;
                    countdown      <= ZERO;
                    request_age    <= ZERO;
                    request_span   <= ZERO;
                end
            end else begin
                active_count <= active_count + ONE;

                if (update_pending) begin
                    countdown   <= countdown - ONE;
                    request_age <= request_age + ONE;
                end else if (active_count == active_compare) begin
                    // Accept an internally generated preload-update request.
                    // It completes automatically at the next reload, without
                    // another request or any receiver-ready input.
                    shadow_period  <= normalized_period;
                    shadow_compare <= normalized_compare;
                    update_pending <= 1'b1;
                    stage_event    <= 1'b1;
                    countdown      <= active_period - active_count;
                    request_span   <= active_period - active_count;
                    request_age    <= ZERO;
                end
            end
        end
    end

    // Bounded response inside the latched scope: an outstanding request
    // from the previous enabled tick must complete before its budget expires.
    always @(posedge clk) begin
        if (pv && window && $past(window && enable && update_pending))
            assert (!update_pending ||
                    (($past(countdown) > ONE) && (countdown != ZERO)));
    end
endmodule