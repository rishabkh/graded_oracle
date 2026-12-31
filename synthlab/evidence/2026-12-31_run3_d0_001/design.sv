module memory_float_multiplier #(
    parameter integer WORD_W = 64,
    parameter integer DEPTH = 16
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    input  wire                  i_sign_a,
    input  wire                  i_sign_b,
    input  wire [WORD_W-1:0]     i_mant_a,
    input  wire [WORD_W-1:0]     i_mant_b,
    input  wire [WORD_W-1:0]     i_exp_a,
    input  wire [WORD_W-1:0]     i_exp_b,
    input  wire                  i_window_begin,
    input  wire                  i_window_end,
    output wire                  o_valid,
    output wire                  o_sign,
    output wire [WORD_W-1:0]     o_mant,
    output wire [WORD_W-1:0]     o_exp,
    output wire [WORD_W-1:0]     o_discarded
);
    // WORD_W >= 2, DEPTH >= 3.
    // Memory-side arithmetic stream, without ready/backpressure.
    // Every i_valid sample is accepted on an enabled edge. Outputs are
    // consumed on enabled edges with o_valid high. Empty input cycles
    // still advance every pipeline stage, so isolated samples drain.
    //
    // Custom floating-point representation:
    // value = (-1)^sign * mantissa * 2^(exponent-(WORD_W-1)).
    // Exponent arithmetic is modular. Zero mantissas are supported;
    // IEEE special encodings are not used. Rounding is nearest-even.

    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] CAPACITY = WORD_W'(DEPTH);
    localparam [WORD_W-1:0] PRODUCT_BIAS = WORD_W'(2*WORD_W-2);
    localparam [WORD_W-1:0] NORMAL_ONE = {1'b1, {(WORD_W-1){1'b0}}};

    // Stage 0: full product and exponent sum.
    // Stage 1: normalized significand and discarded fraction.
    // Stage 2: rounded result. Remaining stages provide fixed latency.
    reg [WORD_W-1:0] hi_pipe [0:DEPTH-1];
    reg [WORD_W-1:0] lo_pipe [0:DEPTH-1];
    reg [WORD_W-1:0] exp_pipe [0:DEPTH-1];
    reg [DEPTH-1:0] sign_pipe;
    reg [DEPTH-1:0] valid_pipe;

    reg [WORD_W-1:0] issued_count;
    reg [WORD_W-1:0] multiplied_count;
    reg [WORD_W-1:0] normalized_count;
    reg [WORD_W-1:0] retired_count;
    reg [WORD_W-1:0] inflight;
    reg window;

    wire [2*WORD_W-1:0] input_product;
    wire [2*WORD_W-1:0] registered_product;
    assign input_product = i_mant_a * i_mant_b;
    assign registered_product = {hi_pipe[0], lo_pipe[0]};

    reg [2*WORD_W-1:0] normalized_product;
    reg [WORD_W-1:0] normalized_exp;
    reg leading_found;
    integer bit_index;

    // Normalize even noncanonical input mantissas, without assumptions.
    always @(*) begin
        normalized_product = {(2*WORD_W){1'b0}};
        normalized_exp = ZERO;
        leading_found = 1'b0;
        for (bit_index = 2*WORD_W-1; bit_index >= 0;
             bit_index = bit_index-1) begin
            if (!leading_found && registered_product[bit_index]) begin
                leading_found = 1'b1;
                normalized_product = registered_product
                                     << (2*WORD_W-1-bit_index);
                normalized_exp = exp_pipe[0]
                                 + WORD_W'(bit_index) - PRODUCT_BIAS;
            end
        end
    end

    wire round_up;
    wire round_overflow;
    wire [WORD_W-1:0] rounded_mant;
    wire [WORD_W-1:0] rounded_exp;

    assign round_up = lo_pipe[1][WORD_W-1]
                      && ((|lo_pipe[1][WORD_W-2:0]) || hi_pipe[1][0]);
    assign round_overflow = round_up && (&hi_pipe[1]);
    assign rounded_mant = round_overflow
                          ? NORMAL_ONE
                          : hi_pipe[1] + (round_up ? ONE : ZERO);
    assign rounded_exp = (hi_pipe[1] == ZERO)
                         ? ZERO
                         : exp_pipe[1] + (round_overflow ? ONE : ZERO);

    // Combinational population of the rounded/output portion.
    reg [WORD_W-1:0] tail_population;
    integer population_index;
    always @(*) begin
        tail_population = ZERO;
        for (population_index = 2; population_index < DEPTH;
             population_index = population_index+1)
            tail_population = tail_population
                              + (valid_pipe[population_index] ? ONE : ZERO);
    end

    integer init_index;
    initial begin
        sign_pipe = {DEPTH{1'b0}};
        valid_pipe = {DEPTH{1'b0}};
        issued_count = ZERO;
        multiplied_count = ZERO;
        normalized_count = ZERO;
        retired_count = ZERO;
        inflight = ZERO;
        window = 1'b0;
        for (init_index = 0; init_index < DEPTH; init_index = init_index+1) begin
            hi_pipe[init_index] = ZERO;
            lo_pipe[init_index] = ZERO;
            exp_pipe[init_index] = ZERO;
        end
    end

    integer stage_index;
    always @(posedge clk) begin
        if (i_ce) begin
            valid_pipe <= {valid_pipe[DEPTH-2:0], i_valid};
            sign_pipe <= {sign_pipe[DEPTH-2:0], i_sign_a ^ i_sign_b};

            hi_pipe[0] <= input_product[2*WORD_W-1:WORD_W];
            lo_pipe[0] <= input_product[WORD_W-1:0];
            exp_pipe[0] <= i_exp_a + i_exp_b;

            hi_pipe[1] <= normalized_product[2*WORD_W-1:WORD_W];
            lo_pipe[1] <= normalized_product[WORD_W-1:0];
            exp_pipe[1] <= normalized_exp;

            hi_pipe[2] <= rounded_mant;
            lo_pipe[2] <= lo_pipe[1];
            exp_pipe[2] <= rounded_exp;

            for (stage_index = 3; stage_index < DEPTH;
                 stage_index = stage_index+1) begin
                hi_pipe[stage_index] <= hi_pipe[stage_index-1];
                lo_pipe[stage_index] <= lo_pipe[stage_index-1];
                exp_pipe[stage_index] <= exp_pipe[stage_index-1];
            end

            // Independent cumulative counts at pipeline boundaries.
            issued_count <= issued_count + (i_valid ? ONE : ZERO);
            multiplied_count <= multiplied_count
                                + (valid_pipe[0] ? ONE : ZERO);
            normalized_count <= normalized_count
                                + (valid_pipe[1] ? ONE : ZERO);
            retired_count <= retired_count
                             + (valid_pipe[DEPTH-1] ? ONE : ZERO);

            case ({i_valid, valid_pipe[DEPTH-1]})
                2'b10: inflight <= inflight + ONE;
                2'b01: inflight <= inflight - ONE;
                default: inflight <= inflight;
            endcase

            // Latched, repeatable monitoring scope; end has priority.
            if (i_window_end)
                window <= 1'b0;
            else if (i_window_begin)
                window <= 1'b1;
        end
    end

    assign o_valid = valid_pipe[DEPTH-1];
    assign o_sign = sign_pipe[DEPTH-1];
    assign o_mant = hi_pipe[DEPTH-1];
    assign o_exp = exp_pipe[DEPTH-1];
    // Exact normalized fraction discarded before rounding.
    assign o_discarded = lo_pipe[DEPTH-1];

    always @(*) begin
        if (window)
            assert (inflight <= CAPACITY);
    end
endmodule