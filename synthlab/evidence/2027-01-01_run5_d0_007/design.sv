module cell_probe_cdr #(
    parameter integer WORD_BITS = 32,
    parameter integer COUNTER_BITS = 32,
    parameter integer OVERSAMPLE = 8
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 i_ce,
    input  wire                 i_serial,
    input  wire                 i_acquire,
    input  wire                 i_lock,
    output reg  [WORD_BITS-1:0]  o_word,
    output wire                 o_bit,
    output reg                  o_valid
);
    // OVERSAMPLE is even and at least eight; WORD_BITS is at least three.
    // COUNTER_BITS can represent OVERSAMPLE. Defaults use 32-bit words
    // and counters, with 32 sample positions in each history register.
    localparam [COUNTER_BITS-1:0] COUNT_ZERO = {COUNTER_BITS{1'b0}};
    localparam [COUNTER_BITS-1:0] COUNT_ONE = 32'd1;
    localparam [COUNTER_BITS-1:0] PHASE_COUNT = OVERSAMPLE;
    localparam [COUNTER_BITS-1:0] LAST_PHASE = OVERSAMPLE - 32'd1;
    localparam [COUNTER_BITS-1:0] FINISH_PHASE = OVERSAMPLE - 32'd2;
    localparam [COUNTER_BITS-1:0] CENTER_PHASE = OVERSAMPLE / 32'd2;
    localparam [COUNTER_BITS-1:0] EARLY_PHASE = CENTER_PHASE - 32'd1;
    localparam [COUNTER_BITS-1:0] LATE_PHASE = CENTER_PHASE + 32'd1;

    localparam [1:0] ST_IDLE = 2'd0;
    localparam [1:0] ST_ARMED = 2'd1;
    localparam [1:0] ST_STARTED = 2'd2;
    localparam [1:0] ST_FINISHED = 2'd3;

    reg [1:0] cdr_state;
    reg [COUNTER_BITS-1:0] sample_phase;
    reg [COUNTER_BITS-1:0] phase_select;
    reg [WORD_BITS-1:0] raw_samples;
    reg [WORD_BITS-1:0] majority_votes;

    // Modular milestone ordinals for the recovered-bit microsequencer.
    reg [COUNTER_BITS-1:0] arm_count;
    reg [COUNTER_BITS-1:0] start_count;
    reg [COUNTER_BITS-1:0] finish_count;
    reg [COUNTER_BITS-1:0] retire_count;

    reg audit_window;
    reg past_valid;

    wire majority_sample;
    wire armed_credit;
    wire started_credit;
    wire [1:0] chain_credits;

    assign majority_sample =
        (i_serial & raw_samples[0]) |
        (i_serial & raw_samples[1]) |
        (raw_samples[0] & raw_samples[1]);

    // A credit identifies an outstanding, correctly numbered predecessor.
    // Starting consumes an arm credit; finishing consumes a start credit.
    assign armed_credit =
        (cdr_state == ST_ARMED) &&
        (arm_count == (retire_count + COUNT_ONE)) &&
        (start_count == retire_count) &&
        (finish_count == retire_count);

    assign started_credit =
        (cdr_state == ST_STARTED) &&
        (arm_count == (retire_count + COUNT_ONE)) &&
        (start_count == (retire_count + COUNT_ONE)) &&
        (finish_count == retire_count);

    assign chain_credits = {started_credit, armed_credit};
    assign o_bit = o_word[0];

    initial begin
        cdr_state = ST_IDLE;
        sample_phase = COUNT_ZERO;
        phase_select = CENTER_PHASE;
        raw_samples = {WORD_BITS{1'b0}};
        majority_votes = {WORD_BITS{1'b0}};
        arm_count = COUNT_ZERO;
        start_count = COUNT_ZERO;
        finish_count = COUNT_ZERO;
        retire_count = COUNT_ZERO;
        audit_window = 1'b0;
        past_valid = 1'b0;
        o_word = {WORD_BITS{1'b0}};
        o_valid = 1'b0;
    end

    // This is a continuously sampled serial interface, not a request queue.
    // i_ce advances sampling time. Outputs are observed on enabled edges;
    // each o_valid event delivers one recovered bit at o_word[0], together
    // with its zero-padded rolling word history. No receiver-ready is needed.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cdr_state <= ST_IDLE;
            sample_phase <= COUNT_ZERO;
            phase_select <= CENTER_PHASE;
            raw_samples <= {WORD_BITS{1'b0}};
            majority_votes <= {WORD_BITS{1'b0}};
            arm_count <= COUNT_ZERO;
            start_count <= COUNT_ZERO;
            finish_count <= COUNT_ZERO;
            retire_count <= COUNT_ZERO;
            audit_window <= 1'b0;
            past_valid <= 1'b0;
            o_word <= {WORD_BITS{1'b0}};
            o_valid <= 1'b0;
        end else if (i_ce) begin
            past_valid <= 1'b1;
            raw_samples <= {raw_samples[WORD_BITS-2:0], i_serial};
            o_valid <= 1'b0;

            if (sample_phase == LAST_PHASE)
                sample_phase <= COUNT_ZERO;
            else
                sample_phase <= sample_phase + COUNT_ONE;

            // Q opens acquisition monitoring; R closes it, with R priority.
            // Without a lock indication, the monitoring window stays open.
            if (i_lock)
                audit_window <= 1'b0;
            else if (i_acquire)
                audit_window <= 1'b1;

            // Boundary-edge tracking chooses an early, nominal, or late
            // three-sample voting phase. A late boundary edge can refine
            // the choice before any possible vote phase is reached.
            if ((sample_phase == COUNT_ONE) &&
                (i_serial != raw_samples[0]))
                phase_select <= LATE_PHASE;

            case (cdr_state)
                ST_IDLE: begin
                    if (sample_phase == COUNT_ZERO) begin
                        phase_select <=
                            (raw_samples[0] != raw_samples[1]) ?
                            EARLY_PHASE : CENTER_PHASE;
                        arm_count <= arm_count + COUNT_ONE;
                        cdr_state <= ST_ARMED;
                    end
                end

                ST_ARMED: begin
                    if (sample_phase == phase_select) begin
                        majority_votes <=
                            {majority_votes[WORD_BITS-2:0], majority_sample};
                        start_count <= start_count + COUNT_ONE;
                        cdr_state <= ST_STARTED;
                    end
                end

                ST_STARTED: begin
                    if (sample_phase == FINISH_PHASE) begin
                        o_word <= majority_votes;
                        o_valid <= 1'b1;
                        finish_count <= finish_count + COUNT_ONE;
                        cdr_state <= ST_FINISHED;
                    end
                end

                ST_FINISHED: begin
                    if (sample_phase == LAST_PHASE) begin
                        retire_count <= retire_count + COUNT_ONE;
                        cdr_state <= ST_IDLE;
                    end
                end
            endcase
        end
    end

    // Chain precedence, after acquisition begins and until lock:
    // a later milestone cannot advance without a change in its ordered
    // predecessor credits. This is one vector-valued no-change property.
    always @(posedge clk) begin
        if (past_valid && audit_window && $stable(chain_credits))
            assert ($stable({start_count, finish_count}));
    end
endmodule
