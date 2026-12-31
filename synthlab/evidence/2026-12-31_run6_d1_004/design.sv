module pixel_tap_serial_reduce #(
    parameter integer WORD_W = 64,
    parameter integer TERM_COUNT = 6,
    parameter integer SPLIT = TERM_COUNT / 2,
    parameter integer STEP_W = $clog2(TERM_COUNT + 1)
) (
    input  wire                            clk,
    input  wire                            in_valid,
    output wire                            in_ready,
    input  wire [TERM_COUNT*WORD_W-1:0]     in_terms,
    input  wire                            in_bad,
    input  wire                            in_frame_end,
    output wire                            out_valid,
    input  wire                            out_ready,
    output reg  [WORD_W-1:0]               rank,
    output reg  [WORD_W-1:0]               lower,
    output reg  [WORD_W-1:0]               upper,
    output reg                             bad,
    output reg                             frame_end,
    output reg                             busy,
    output reg  [STEP_W-1:0]               step,
    output reg  [TERM_COUNT*WORD_W-1:0]     stored_terms
);
    reg [WORD_W-1:0] contribution [0:TERM_COUNT-1];
    integer pack_i, init_i, load_i;
    assign in_ready = !busy;
    assign out_valid = busy && (step == TERM_COUNT);
    wire take_request = in_valid && in_ready;
    wire send_result = out_valid && out_ready;
    wire accumulate = busy && (step < TERM_COUNT);

    always @* begin
        for (pack_i = 0; pack_i < TERM_COUNT; pack_i = pack_i + 1)
            stored_terms[pack_i*WORD_W +: WORD_W] = contribution[pack_i];
    end

    initial begin
        busy = 1'b0;
        step = {STEP_W{1'b0}};
        rank = 64'd0;
        lower = 64'd0;
        upper = 64'd0;
        bad = 1'b0;
        frame_end = 1'b0;
        for (init_i = 0; init_i < TERM_COUNT; init_i = init_i + 1)
            contribution[init_i] = 64'd0;
    end

    always @(posedge clk) begin
        if (take_request) begin
            busy <= 1'b1;
            step <= {STEP_W{1'b0}};
            rank <= 64'd0;
            lower <= 64'd0;
            upper <= 64'd0;
            bad <= in_bad;
            frame_end <= in_frame_end;
            for (load_i = 0; load_i < TERM_COUNT; load_i = load_i + 1)
                contribution[load_i] <= in_terms[load_i*WORD_W +: WORD_W];
        end else if (accumulate) begin
            rank <= rank + contribution[step];
            if (step < SPLIT)
                lower <= lower + contribution[step];
            else
                upper <= upper + contribution[step];
            step <= step + 1'b1;
        end else if (send_result) begin
            busy <= 1'b0;
        end
    end
endmodule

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
    output reg                   o_frame_end,
    output wire                  reducer_busy,
    output wire [$clog2(ACTIVE_LINES+1)-1:0] reducer_step,
    output wire [WORD_W-1:0]     reducer_lower,
    output wire [WORD_W-1:0]     reducer_upper,
    output wire [WORD_W-1:0]     reducer_rank,
    output wire [ACTIVE_LINES*WORD_W-1:0] reducer_terms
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
    reg [ACTIVE_LINES*WORD_W-1:0] launch_terms;
    reg input_bad;
    integer p, q;

    always @* begin
        seen = 64'd0;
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
            launch_terms[q*WORD_W +: WORD_W] = terms[q];
        end
        input_bad = (seen != EXPECTED_ACTIVE);
    end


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
    wire result_valid, result_bad, result_frame_end;
    wire result_ready = (state == EMPTY) || o_ready;
    pixel_tap_serial_reduce #(
        .WORD_W(WORD_W),
        .TERM_COUNT(ACTIVE_LINES)
    ) rank_reducer (
        .clk(clk),
        .in_valid(i_valid),
        .in_ready(i_ready),
        .in_terms(launch_terms),
        .in_bad(input_bad),
        .in_frame_end(i_frame_end),
        .out_valid(result_valid),
        .out_ready(result_ready),
        .rank(reducer_rank),
        .lower(reducer_lower),
        .upper(reducer_upper),
        .bad(result_bad),
        .frame_end(result_frame_end),
        .busy(reducer_busy),
        .step(reducer_step),
        .stored_terms(reducer_terms)
    );
    wire take_result = result_valid && result_ready;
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
        // Completed reductions wait independently of the output holding slot.
        if (take_result) begin
            state <= FULL;
            o_rank <= reducer_rank;
            o_lower_rank <= reducer_lower;
            o_upper_rank <= reducer_upper;
            o_bad <= result_bad;
            o_frame_end <= result_frame_end;
            for (w = 0; w < ACTIVE_LINES; w = w + 1)
                shadow_terms[w*WORD_W +: WORD_W] <=
                    reducer_terms[w*WORD_W +: WORD_W];
        end else if (take_output) begin
            state <= EMPTY;
        end
        if (take_input && i_frame_end)
            before_frame_end <= 1'b0;

        if (take_input || take_result || take_output)
            past_valid <= 1'b1;
    end

    // Before the first accepted frame-end marker, an observed rank change
    // requires changed provenance from an earlier input-acceptance event.
    always @(posedge clk)
        if (past_valid && before_frame_end && o_valid &&
            $stable(shadow_terms))
            assert ($stable(o_rank));
endmodule
