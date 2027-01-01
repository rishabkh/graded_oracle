module pll_window_lock_monitor #(
    parameter [63:0] LOCK_SAMPLES = 64'd6,
    parameter signed [63:0] PHASE_WINDOW = 64'sd8
) (
    input  wire               clk,
    input  wire               rst_n,
    input  wire               i_ce,
    input  wire               sample_valid,
    input  wire signed [63:0] phase_error,
    output wire               sample_ready,
    output reg                locked,
    output wire               qualification_pending,
    output reg  [63:0]        consecutive_count,
    output reg  [63:0]        sample_total,
    output reg  [63:0]        in_window_total,
    output reg  [63:0]        out_of_window_total,
    output reg  [63:0]        streak_origin
);

    reg [63:0] lock_deadline;
    reg        scope_armed;
    wire       sample_in_window;

    // Every accepted sample is processed immediately; there is no queue.
    assign sample_ready = rst_n && i_ce;
    assign sample_in_window = (phase_error >= -PHASE_WINDOW) &&
                              (phase_error <=  PHASE_WINDOW);

    // Absolute sample-tag monitor for completion of qualification.
    assign qualification_pending = (sample_total != lock_deadline);

    // Diagnostic totals and tags use modulo-2^64 arithmetic.
    // streak_origin identifies the beginning of the capped good-sample run
    // in the cumulative in-window sample coordinate system.
    initial begin
        locked              = 1'b0;
        consecutive_count   = 64'd0;
        sample_total        = 64'd0;
        in_window_total     = 64'd0;
        out_of_window_total = 64'd0;
        streak_origin       = 64'd0;
        lock_deadline       = LOCK_SAMPLES;
        scope_armed         = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            locked              <= 1'b0;
            consecutive_count   <= 64'd0;
            sample_total        <= 64'd0;
            in_window_total     <= 64'd0;
            out_of_window_total <= 64'd0;
            streak_origin       <= 64'd0;
            lock_deadline       <= LOCK_SAMPLES;
            scope_armed         <= 1'b0;
        end else if (i_ce && sample_valid) begin
            sample_total <= sample_total + 64'd1;

            // Q: the first accepted phase sample. Sticky until reset.
            scope_armed <= 1'b1;

            if (sample_in_window) begin
                in_window_total <= in_window_total + 64'd1;
                if (consecutive_count < LOCK_SAMPLES) begin
                    consecutive_count <= consecutive_count + 64'd1;
                    locked <= (consecutive_count ==
                               (LOCK_SAMPLES - 64'd1));
                end else begin
                    // Already qualified: slide the capped observation window
                    // and its absolute completion tag together.
                    streak_origin <= streak_origin + 64'd1;
                    lock_deadline <= lock_deadline + 64'd1;
                    locked        <= 1'b1;
                end
            end else begin
                // A rejected phase measurement breaks the consecutive run.
                out_of_window_total <= out_of_window_total + 64'd1;
                consecutive_count   <= 64'd0;
                locked              <= 1'b0;
                streak_origin       <= in_window_total;
                lock_deadline       <= sample_total + 64'd1 + LOCK_SAMPLES;
            end
        end
    end

    always @(posedge clk)
        if (scope_armed)
            assert (!(locked && qualification_pending));

endmodule
