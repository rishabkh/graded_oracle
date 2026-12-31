module pixel_tap_rank_encoder #(
    parameter integer WORD_W = 64,
    parameter integer ACTIVE_LINES = 6
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  i_ready,
    input  wire [WORD_W-1:0]     i_lines,
    input  wire                  i_frame_end,
    output wire                  o_valid,
    input  wire                  o_ready,
    output reg  [WORD_W-1:0]     o_rank,
    output reg  [WORD_W-1:0]     o_lower_rank,
    output reg  [WORD_W-1:0]     o_upper_rank,
    output reg                   o_bad,
    output reg                   o_frame_end
);
    // Encode the selected pixel-tap positions in colexicographic order.
    // For positions p[0] < ... < p[K-1], rank = sum C(p[j], j+1).
    // The two component outputs partition that sum by active-line ordinal.
    // Malformed vectors still produce one output item, marked by o_bad.
    localparam integer SPLIT = ACTIVE_LINES / 2;
    localparam [WORD_W-1:0] EXPECTED_ACTIVE = ACTIVE_LINES;

    typedef enum logic [0:0] {
        EMPTY = 1'b0,
        FULL  = 1'b1
    } state_t;
    state_t state;

    // Six provenance words at the default parameterization. Each records
    // one binomial contribution from the accepted input that produced o_rank.
    reg [ACTIVE_LINES*WORD_W-1:0] shadow_terms;
    reg past_valid;
    reg before_frame_end;

    // This function is evaluated only with elaboration-time arguments.
    function automatic [WORD_W-1:0] binomial_constant;
        input integer n;
        input integer k;
        integer j;
        reg [WORD_W-1:0] value;
        begin
            value = 64'd1;
            if (k > n) begin
                value = 64'd0;
            end else begin
                for (j = 1; j <= k; j = j + 1)
                    value = (value * (n - j + 1)) / j;
            end
            binomial_constant = value;
        end
    endfunction

    wire [WORD_W-1:0] coefficient [0:WORD_W-1][0:ACTIVE_LINES-1];
    genvar gp, gk;
    generate
        for (gp = 0; gp < WORD_W; gp = gp + 1) begin : g_position
            for (gk = 0; gk < ACTIVE_LINES; gk = gk + 1) begin : g_ordinal
                localparam [WORD_W-1:0] COEFFICIENT =
                    binomial_constant(gp, gk + 1);
                assign coefficient[gp][gk] = COEFFICIENT;
            end
        end
    endgenerate

    reg [WORD_W-1:0] terms [0:ACTIVE_LINES-1];
    reg [WORD_W-1:0] seen;
    reg [WORD_W-1:0] next_lower;
    reg [WORD_W-1:0] next_upper;
    reg input_bad;
    integer p, q;

    always @* begin
        seen = 64'd0;
        next_lower = 64'd0;
        next_upper = 64'd0;
        input_bad = 1'b0;
        for (q = 0; q < ACTIVE_LINES; q = q + 1)
            terms[q] = 64'd0;

        for (p = 0; p < WORD_W; p = p + 1) begin
            if (i_lines[p]) begin
                for (q = 0; q < ACTIVE_LINES; q = q + 1) begin
                    if (seen == q)
                        terms[q] = coefficient[p][q];
                end
                seen = seen + 64'd1;
            end
        end

        for (q = 0; q < ACTIVE_LINES; q = q + 1) begin
            if (q < SPLIT)
                next_lower = next_lower + terms[q];
            else
                next_upper = next_upper + terms[q];
        end
        input_bad = (seen != EXPECTED_ACTIVE);
    end

    wire [WORD_W-1:0] next_rank = next_lower + next_upper;

    reg [WORD_W-1:0] shadow_lower;
    reg [WORD_W-1:0] shadow_upper;
    integer s;
    always @* begin
        shadow_lower = 64'd0;
        shadow_upper = 64'd0;
        for (s = 0; s < ACTIVE_LINES; s = s + 1) begin
            if (s < SPLIT)
                shadow_lower = shadow_lower +
                    shadow_terms[s*WORD_W +: WORD_W];
            else
                shadow_upper = shadow_upper +
                    shadow_terms[s*WORD_W +: WORD_W];
        end
    end

    assign o_valid = (state == FULL);
    assign i_ready = (state == EMPTY) || o_ready;
    wire take_input = i_valid && i_ready;
    wire take_output = o_valid && o_ready;

    initial begin
        state = EMPTY;
        shadow_terms = {(ACTIVE_LINES*WORD_W){1'b0}};
        o_rank = 64'd0;
        o_lower_rank = 64'd0;
        o_upper_rank = 64'd0;
        o_bad = 1'b0;
        o_frame_end = 1'b0;
        past_valid = 1'b0;
        before_frame_end = 1'b1;
    end

    integer w;
    always @(posedge clk) begin
        // No handshake means no state changes. A full slot is replaced only
        // when the receiver consumes its previous item on this same edge.
        if (take_input) begin
            state <= FULL;
            o_rank <= next_rank;
            o_lower_rank <= next_lower;
            o_upper_rank <= next_upper;
            o_bad <= input_bad;
            o_frame_end <= i_frame_end;
            for (w = 0; w < ACTIVE_LINES; w = w + 1)
                shadow_terms[w*WORD_W +: WORD_W] <= terms[w];
            if (i_frame_end)
                before_frame_end <= 1'b0;
        end else if (take_output) begin
            state <= EMPTY;
        end

        if (take_input || take_output)
            past_valid <= 1'b1;
    end

    // Before the first accepted frame-end marker, an observed rank change
    // requires changed provenance from an earlier input-acceptance event.
    always @(posedge clk)
        if (past_valid && before_frame_end && o_valid &&
            $stable(shadow_terms))
            assert ($stable(o_rank));
endmodule
