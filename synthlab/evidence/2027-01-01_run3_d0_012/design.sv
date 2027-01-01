module activation_hysteresis_settler #(
    parameter integer WORD_W = 128,
    parameter integer BAND_BITS = 4
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_sample,
    input  wire [WORD_W-1:0]     in_band_base,
    output wire [WORD_W-1:0]     result_word,
    output wire                  result_high,
    output reg                   result_valid,
    output reg                   deadline_expired
);
    // Supported parameter range: 1 <= BAND_BITS <= WORD_W.
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] BAND_MASK =
        {{(WORD_W-BAND_BITS){1'b0}}, {BAND_BITS{1'b1}}};

    typedef enum logic [0:0] {
        IDLE   = 1'b0,
        SETTLE = 1'b1
    } state_t;

    state_t state;
    reg [WORD_W-1:0] sample_q;
    reg [WORD_W-1:0] fall_threshold;
    reg [WORD_W-1:0] rise_threshold;
    reg                  level_q;
    reg [1:0]            deadline;
    reg                  history_valid;

    wire would_toggle;
    assign would_toggle =
        ((!level_q) && (sample_q >= rise_threshold)) ||
        (level_q && (sample_q <= fall_threshold));

    assign in_ready    = i_ce && (state == IDLE);
    assign result_word = sample_q;
    assign result_high = level_q;

    // The input is backpressured while a sample is being settled.
    // Results are an unbackpressured, sticky status interface: valid
    // and its data remain available until the next accepted request.
    initial begin
        state            = IDLE;
        sample_q         = WORD_ZERO;
        fall_threshold   = WORD_ZERO;
        rise_threshold   = BAND_MASK;
        level_q          = 1'b0;
        deadline         = 2'd0;
        result_valid     = 1'b0;
        deadline_expired = 1'b0;
        history_valid    = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // History qualification only, not request-dependent arming.
            history_valid <= 1'b1;
            case (state)
                IDLE: begin
                    if (in_valid && in_ready) begin
                        sample_q         <= in_sample;
                        fall_threshold   <= in_band_base & ~BAND_MASK;
                        rise_threshold   <= in_band_base | BAND_MASK;
                        deadline         <= 2'd2;
                        deadline_expired <= 1'b0;
                        result_valid     <= 1'b0;
                        state            <= SETTLE;
                    end
                end

                SETTLE: begin
                    // Reevaluate the registered hysteresis level until
                    // it is a fixed point for the captured activation.
                    // Ordered thresholds permit at most one toggle,
                    // followed by one confirmation cycle.
                    if (would_toggle) begin
                        level_q <= ~level_q;
                        if (deadline != 2'd0)
                            deadline <= deadline - 2'd1;
                        deadline_expired <= (deadline <= 2'd1);
                    end else begin
                        state            <= IDLE;
                        deadline         <= 2'd0;
                        deadline_expired <= 1'b0;
                        result_valid     <= 1'b1;
                    end
                end
            endcase
        end
        // i_ce low freezes every register. Once enabled, an accepted
        // request completes within two enabled cycles without more input.
    end

    // While the request remains outstanding, expiration must not change.
    // Since expiration starts clear, this forbids exhausting its budget
    // before completion. The check applies globally after history exists.
    always @(posedge clk) begin
        if (history_valid && (state == SETTLE) && $stable(state))
            assert ($stable(deadline_expired));
    end
endmodule