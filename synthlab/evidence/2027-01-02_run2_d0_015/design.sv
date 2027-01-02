module mitchell_normalization_stream #(
    parameter integer DATA_W = 8,
    parameter integer DEPTH = 16
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    input  wire [DATA_W-1:0]     i_a,
    input  wire [DATA_W-1:0]     i_b,
    input  wire                  i_window_open,
    input  wire                  i_window_close,
    output wire                  o_valid,
    output wire [DATA_W-1:0]     o_product,
    output wire [7:0]            o_pending_norm
);
    // Supported configurations use DATA_W >= 8 and even DEPTH, 2 through 16.
    // Every i_valid sample is accepted on an i_ce edge. There is no
    // backpressure. Output transfers also occur on i_ce edges; deasserting
    // i_valid does not prevent previously accepted samples from advancing.
    // The product is the low DATA_W bits of the unsigned Mitchell result.
    localparam integer HALF = DEPTH / 2;
    localparam [DATA_W-1:0] LEAD_MAX = DATA_W - 1;
    localparam [DATA_W-1:0] EXP_MAX = 2 * DATA_W - 1;
    localparam [DATA_W-1:0] FRAC_MASK =
        {1'b0, {(DATA_W-1){1'b1}}};
    localparam [7:0] PIPE_LIMIT = DEPTH;

    function automatic [DATA_W-1:0] leading_one;
        input [DATA_W-1:0] x;
        integer k;
        begin
            leading_one = {DATA_W{1'b0}};
            for (k = 0; k < DATA_W; k = k + 1)
                if (x[k])
                    leading_one = k;
        end
    endfunction

    function automatic [DATA_W-1:0] fractional_log;
        input [DATA_W-1:0] x;
        input [DATA_W-1:0] exponent;
        begin
            fractional_log =
                (x << (LEAD_MAX - exponent)) & FRAC_MASK;
        end
    endfunction

    function automatic [DATA_W-1:0] approximate_antilog;
        input [DATA_W-1:0] exponent;
        input [DATA_W-1:0] fraction;
        reg [DATA_W-1:0] significand;
        begin
            significand = {1'b1, fraction[DATA_W-2:0]};
            if (exponent >= LEAD_MAX)
                approximate_antilog = significand << (exponent - LEAD_MAX);
            else
                approximate_antilog = significand >> (LEAD_MAX - exponent);
        end
    endfunction

    reg [DATA_W-1:0] lead_a, lead_b;
    reg [DATA_W-1:0] frac_a, frac_b;
    reg lead_valid, lead_zero;

    reg [DATA_W-1:0] log_exponent, log_fraction;
    reg log_valid, log_zero, log_normalized;

    reg [DATA_W-1:0] product_pipe [0:DEPTH-1];
    reg [DEPTH-1:0] valid_pipe;
    reg [DEPTH-1:0] norm_pipe;

    // Count carry-renormalized products resident in the result pipeline.
    // The two bank counters use the token crossing their shared boundary.
    reg [7:0] low_count, high_count, pending_norm;
    reg window;

    wire [DATA_W-1:0] fraction_sum = frac_a + frac_b;
    wire norm_in = log_valid && log_normalized;
    wire [7:0] entering_norm = {7'd0, norm_in};
    wire [7:0] crossing_norm = {7'd0, norm_pipe[HALF-1]};
    wire [7:0] leaving_norm = {7'd0, norm_pipe[DEPTH-1]};

    function automatic [7:0] population_low;
        input [DEPTH-1:0] bits;
        integer k;
        begin
            population_low = 8'd0;
            for (k = 0; k < HALF; k = k + 1)
                population_low = population_low + {7'd0, bits[k]};
        end
    endfunction

    function automatic [7:0] population_high;
        input [DEPTH-1:0] bits;
        integer k;
        begin
            population_high = 8'd0;
            for (k = HALF; k < DEPTH; k = k + 1)
                population_high = population_high + {7'd0, bits[k]};
        end
    endfunction

    wire [7:0] low_population = population_low(norm_pipe);
    wire [7:0] high_population = population_high(norm_pipe);

    integer init_index;
    initial begin
        lead_a = {DATA_W{1'b0}};
        lead_b = {DATA_W{1'b0}};
        frac_a = {DATA_W{1'b0}};
        frac_b = {DATA_W{1'b0}};
        lead_valid = 1'b0;
        lead_zero = 1'b1;
        log_exponent = {DATA_W{1'b0}};
        log_fraction = {DATA_W{1'b0}};
        log_valid = 1'b0;
        log_zero = 1'b1;
        log_normalized = 1'b0;
        valid_pipe = {DEPTH{1'b0}};
        norm_pipe = {DEPTH{1'b0}};
        low_count = 8'd0;
        high_count = 8'd0;
        pending_norm = 8'd0;
        window = 1'b0;
        for (init_index = 0; init_index < DEPTH; init_index = init_index + 1)
            product_pipe[init_index] = {DATA_W{1'b0}};
    end

    integer shift_index;
    always @(posedge clk) begin
        if (i_ce) begin
            // Latched after-open/until-close observation scope.
            if (i_window_close)
                window <= 1'b0;
            else if (i_window_open)
                window <= 1'b1;

            // First logarithm stage: leading-one positions and fractions.
            lead_a <= leading_one(i_a);
            lead_b <= leading_one(i_b);
            frac_a <= fractional_log(i_a, leading_one(i_a));
            frac_b <= fractional_log(i_b, leading_one(i_b));
            lead_valid <= i_valid;
            lead_zero <= (i_a == {DATA_W{1'b0}}) ||
                         (i_b == {DATA_W{1'b0}});

            // Add approximate logarithms, carrying the fractional overflow
            // into the integer exponent.
            log_exponent <= lead_a + lead_b +
                            {{(DATA_W-1){1'b0}}, fraction_sum[DATA_W-1]};
            log_fraction <= {1'b0, fraction_sum[DATA_W-2:0]};
            log_valid <= lead_valid;
            log_zero <= lead_zero;
            log_normalized <= fraction_sum[DATA_W-1] && !lead_zero;

            // Antilog and fixed-latency result transport.
            if (log_zero)
                product_pipe[0] <= {DATA_W{1'b0}};
            else
                product_pipe[0] <=
                    approximate_antilog(log_exponent, log_fraction);
            for (shift_index = 1; shift_index < DEPTH;
                 shift_index = shift_index + 1)
                product_pipe[shift_index] <= product_pipe[shift_index-1];

            valid_pipe <= {valid_pipe[DEPTH-2:0], log_valid};
            norm_pipe <= {norm_pipe[DEPTH-2:0], norm_in};
            low_count <= low_count + entering_norm - crossing_norm;
            high_count <= high_count + crossing_norm - leaving_norm;
            pending_norm <= pending_norm + entering_norm - leaving_norm;
        end
    end

    assign o_valid = valid_pipe[DEPTH-1];
    assign o_product = product_pipe[DEPTH-1];
    assign o_pending_norm = pending_norm;

    always @(posedge clk)
        if (window)
            assert (pending_norm <= PIPE_LIMIT);
endmodule
