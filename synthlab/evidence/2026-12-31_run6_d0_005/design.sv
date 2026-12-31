module trace_bitslip_auditor #(
    parameter integer WORD_BITS = 64,
    parameter integer COUNTER_BITS = 64
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire [WORD_BITS-1:0] i_word,
    input  wire                 i_slip,
    input  wire                 i_lock,
    output reg  [WORD_BITS-1:0] o_word,
    output reg                  o_valid,
    output reg                  o_zero,
    output reg                  o_ones
);
    // WORD_BITS is a power of two; COUNTER_BITS can represent WORD_BITS.
    localparam [COUNTER_BITS-1:0] SLIP_MASK = WORD_BITS - 64'd1;
    localparam [COUNTER_BITS-1:0] COUNT_ONE = 64'd1;

    // Two consecutive raw words form the bit-slip window.
    reg [WORD_BITS-1:0] window_lo;
    reg [WORD_BITS-1:0] window_hi;
    reg [COUNTER_BITS-1:0] slip_offset;

    // Independent trace-audit history: modular prefix sums and slip tally.
    reg [WORD_BITS-1:0] prefix_now;
    reg [WORD_BITS-1:0] prefix_prev;
    reg [WORD_BITS-1:0] prefix_older;
    reg [COUNTER_BITS-1:0] slip_events;
    reg [WORD_BITS-1:0] source_shadow;

    reg have_word;
    reg before_lock;

    wire [(2*WORD_BITS)-1:0] window_bits;
    wire [(2*WORD_BITS)-1:0] audit_bits;
    wire [WORD_BITS-1:0] selected_word;
    wire [WORD_BITS-1:0] audited_word;

    assign window_bits = {window_hi, window_lo};
    assign audit_bits = {
        (prefix_prev - prefix_older),
        (prefix_now - prefix_prev)
    };
    assign selected_word = window_bits >> slip_offset;
    assign audited_word = audit_bits >> (slip_events & SLIP_MASK);

    initial begin
        window_lo = {WORD_BITS{1'b0}};
        window_hi = {WORD_BITS{1'b0}};
        slip_offset = {COUNTER_BITS{1'b0}};
        prefix_now = {WORD_BITS{1'b0}};
        prefix_prev = {WORD_BITS{1'b0}};
        prefix_older = {WORD_BITS{1'b0}};
        slip_events = {COUNTER_BITS{1'b0}};
        source_shadow = {WORD_BITS{1'b0}};
        have_word = 1'b0;
        before_lock = 1'b1;
        o_word = {WORD_BITS{1'b0}};
        o_valid = 1'b0;
        o_zero = 1'b0;
        o_ones = 1'b0;
    end

    // i_ce is the common sampling enable, not a request handshake.
    // Every enabled edge samples a raw word and reports the preceding
    // aligned window. Startup history is zero-padded. Output samples are
    // observed on enabled edges, with no receiver-ready dependency.
    always @(posedge clk) begin
        if (i_ce) begin
            window_hi <= window_lo;
            window_lo <= i_word;

            prefix_now <= prefix_now + i_word;
            prefix_prev <= prefix_now;
            prefix_older <= prefix_prev;

            if (i_slip) begin
                slip_offset <= (slip_offset + COUNT_ONE) & SLIP_MASK;
                slip_events <= slip_events + COUNT_ONE;
            end

            have_word <= 1'b1;
            o_word <= selected_word;
            o_valid <= have_word;
            o_zero <= have_word &&
                      (selected_word == {WORD_BITS{1'b0}});
            o_ones <= have_word &&
                      (selected_word == {WORD_BITS{1'b1}});

            // Record the earlier source value independently of detection.
            source_shadow <= audited_word;

            // The audit scope ends permanently at the first lock event.
            if (i_lock)
                before_lock <= 1'b0;
        end
    end

    // Before lock, either observed training symbol must be preceded by
    // the corresponding value in the recorded source history.
    always @(posedge clk) begin
        if (before_lock && o_valid) begin
            assert ((!o_zero) ||
                    (source_shadow == {WORD_BITS{1'b0}}));
            assert ((!o_ones) ||
                    (source_shadow == {WORD_BITS{1'b1}}));
        end
    end
endmodule
