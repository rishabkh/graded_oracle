module receive_phase_vote_controller #(
    parameter integer WORD_BITS = 64
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire                 i_vote_valid,
    input  wire                 i_vote_early,
    input  wire                 i_begin_training,
    input  wire                 i_lock,
    output wire                 o_vote_ready,
    input  wire                 i_out_ready,
    output wire                 o_valid,
    output reg  [WORD_BITS-1:0] o_phase,
    output reg  [WORD_BITS-1:0] o_quadrature
);
    // WORD_BITS >= 2. Arithmetic wraps modulo the phase-code range.
    localparam [WORD_BITS-1:0] ZERO = 64'd0;
    localparam [WORD_BITS-1:0] ONE = 64'd1;
    localparam [WORD_BITS-1:0] NEG_ONE = {WORD_BITS{1'b1}};
    localparam [WORD_BITS-1:0] QUARTER_CODE =
        {2'b01, {(WORD_BITS-2){1'b0}}};

    typedef enum logic [1:0] {
        IDLE      = 2'b00,
        INTEGRATE = 2'b01,
        TRACK     = 2'b10,
        COMMIT    = 2'b11
    } state_t;
    state_t state;

    reg [WORD_BITS-1:0] vote_integrator;
    reg [WORD_BITS-1:0] frequency_accumulator;
    reg vote_early;
    reg result_pending;
    reg training_window;

    // Preserve the loop state that preceded the accepted vote.
    reg [WORD_BITS-1:0] integrator_shadow;
    reg [WORD_BITS-1:0] frequency_shadow;
    reg [WORD_BITS-1:0] phase_shadow;

    wire [WORD_BITS-1:0] vote_step;
    wire [WORD_BITS-1:0] expected_phase;
    assign vote_step = vote_early ? ONE : NEG_ONE;
    assign expected_phase = phase_shadow +
                            (frequency_shadow +
                             (integrator_shadow + vote_step));

    // Qualifying valid and ready with i_ce prevents transfers while paused.
    // Output validity never depends on the receiver's readiness.
    assign o_valid = i_ce && result_pending;
    assign o_vote_ready = i_ce && (state == IDLE) &&
                          (!result_pending || i_out_ready);

    initial begin
        state = IDLE;
        vote_integrator = ZERO;
        frequency_accumulator = ZERO;
        vote_early = 1'b1;
        result_pending = 1'b0;
        training_window = 1'b0;
        integrator_shadow = ZERO;
        frequency_shadow = ZERO;
        phase_shadow = ZERO;
        o_phase = ZERO;
        o_quadrature = QUARTER_CODE;
    end

    // A cascaded integral loop: integrate the vote, track frequency,
    // then advance the primary and quadrature receive-phase codes.
    // Every accepted vote completes after three further enabled edges,
    // independently of subsequent votes and of receiver readiness.
    always @(posedge clk) begin
        if (i_ce) begin
            if (result_pending && i_out_ready)
                result_pending <= 1'b0;

            // Scope: after an accepted training-start vote until lock.
            // Lock has priority if both events occur together.
            if (i_lock)
                training_window <= 1'b0;

            case (state)
                IDLE: begin
                    if (i_vote_valid && o_vote_ready) begin
                        vote_early <= i_vote_early;
                        integrator_shadow <= vote_integrator;
                        frequency_shadow <= frequency_accumulator;
                        phase_shadow <= o_phase;
                        result_pending <= 1'b0;
                        state <= INTEGRATE;
                        if (i_begin_training && !i_lock)
                            training_window <= 1'b1;
                    end
                end

                INTEGRATE: begin
                    vote_integrator <= vote_integrator + vote_step;
                    state <= TRACK;
                end

                TRACK: begin
                    frequency_accumulator <=
                        frequency_accumulator + vote_integrator;
                    state <= COMMIT;
                end

                COMMIT: begin
                    o_phase <= o_phase + frequency_accumulator;
                    o_quadrature <=
                        (o_phase + frequency_accumulator) + QUARTER_CODE;
                    result_pending <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end

    // Each observed command must correspond to the loop state and vote
    // recorded earlier, when that command's request was accepted.
    always @(posedge clk) begin
        if (training_window && result_pending) begin
            assert (o_phase == expected_phase);
            assert (o_quadrature == (expected_phase + QUARTER_CODE));
        end
    end
endmodule
