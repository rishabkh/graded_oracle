module can_symbol_gf_trace #(
    parameter WORD_W = 32,
    parameter FIELD_BITS = 6,
    parameter ROM_DEPTH = (32'd1 << FIELD_BITS),
    parameter [WORD_W-1:0] FIELD_POLY = 32'h00000043
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_a,
    input  wire [WORD_W-1:0]     in_b,
    input  wire                  in_div,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [WORD_W-1:0]     out_symbol,
    output wire                  out_div_zero,
    output wire [WORD_W-1:0]     trace_log_a,
    output wire [WORD_W-1:0]     trace_log_b,
    output wire [WORD_W-1:0]     trace_last_symbol,
    output wire                  trace_last_div
);
    // Field-symbol arithmetic for a framed-bus transmit path.
    // Defaults implement GF(64), with primitive polynomial x^6+x+1.
    // The low FIELD_BITS bits are field elements; upper operand bits
    // are retained as request metadata. Each ROM has 64 32-bit entries.
    // Division by zero produces zero with out_div_zero asserted.
    // Trace outputs are passive diagnostics, not additional item streams.

    localparam [WORD_W-1:0] FIELD_ORDER = ROM_DEPTH - 32'd1;
    localparam [WORD_W-1:0] FIELD_MASK  = ROM_DEPTH - 32'd1;

    function automatic [WORD_W-1:0] field_double;
        input [WORD_W-1:0] value;
        begin
            if (value[FIELD_BITS-1])
                field_double = (value << 32'd1) ^ FIELD_POLY;
            else
                field_double = value << 32'd1;
        end
    endfunction

    // These two functions are evaluated only for constant ROM entries.
    function automatic [WORD_W-1:0] make_log;
        input [WORD_W-1:0] value;
        reg [WORD_W-1:0] power_value;
        integer n;
        begin
            make_log = 32'd0;
            power_value = 32'd1;
            for (n = 32'd0; n < ROM_DEPTH - 32'd1; n = n + 32'd1) begin
                if (power_value == value)
                    make_log = n;
                power_value = field_double(power_value);
            end
        end
    endfunction

    function automatic [WORD_W-1:0] make_antilog;
        input [WORD_W-1:0] exponent;
        reg [WORD_W-1:0] power_value;
        integer n;
        begin
            power_value = 32'd1;
            for (n = 32'd0; n < ROM_DEPTH - 32'd1; n = n + 32'd1) begin
                if (n < exponent)
                    power_value = field_double(power_value);
            end
            make_antilog = power_value;
        end
    endfunction

    wire [WORD_W-1:0] log_rom [0:ROM_DEPTH-1];
    wire [WORD_W-1:0] antilog_rom [0:ROM_DEPTH-1];
    genvar g;
    generate
        for (g = 32'd0; g < ROM_DEPTH; g = g + 32'd1) begin : rom_entries
            localparam [WORD_W-1:0] ENTRY = g;
            assign log_rom[g] = make_log(ENTRY);
            assign antilog_rom[g] = make_antilog(ENTRY);
        end
    endgenerate

    // Add or subtract logarithms modulo the multiplicative-group order.
    function automatic [WORD_W-1:0] exp_op;
        input [WORD_W-1:0] a_exp;
        input [WORD_W-1:0] b_exp;
        input divide;
        reg [WORD_W-1:0] total;
        begin
            if (divide) begin
                if (a_exp >= b_exp)
                    exp_op = a_exp - b_exp;
                else
                    exp_op = a_exp + FIELD_ORDER - b_exp;
            end else begin
                total = a_exp + b_exp;
                if (total >= FIELD_ORDER)
                    exp_op = total - FIELD_ORDER;
                else
                    exp_op = total;
            end
        end
    endfunction

    reg pending;
    reg [WORD_W-1:0] req_a;
    reg [WORD_W-1:0] req_b;
    reg req_div;
    reg [WORD_W-1:0] log_a;
    reg [WORD_W-1:0] log_b;
    reg [WORD_W-1:0] exp_sum;

    // Shadow operands originated at input acceptance. On output transfer,
    // retain them with the symbol actually transmitted, for trace checking.
    reg [WORD_W-1:0] last_a;
    reg [WORD_W-1:0] last_b;
    reg last_div;
    reg [WORD_W-1:0] last_data;

    initial begin
        pending = 1'b0;
        req_a = 32'd0;
        req_b = 32'd0;
        req_div = 1'b0;
        log_a = 32'd0;
        log_b = 32'd0;
        exp_sum = 32'd0;
        last_a = 32'd0;
        last_b = 32'd0;
        last_div = 1'b0;
        last_data = 32'd0;
    end

    wire [WORD_W-1:0] incoming_log_a;
    wire [WORD_W-1:0] incoming_log_b;
    assign incoming_log_a = log_rom[in_a[FIELD_BITS-1:0]];
    assign incoming_log_b = log_rom[in_b[FIELD_BITS-1:0]];

    assign in_ready = !pending || out_ready;
    assign out_valid = pending;
    assign out_symbol = ((req_a[FIELD_BITS-1:0] == 32'd0) ||
                         (req_b[FIELD_BITS-1:0] == 32'd0))
                        ? 32'd0
                        : antilog_rom[exp_sum[FIELD_BITS-1:0]];
    assign out_div_zero = pending && req_div &&
                         (req_b[FIELD_BITS-1:0] == 32'd0);
    assign trace_log_a = log_a;
    assign trace_log_b = log_b;
    assign trace_last_symbol = last_data;
    assign trace_last_div = last_div;

    always @(posedge clk) begin
        // A simultaneous transfer and acceptance replaces the occupied slot.
        // Nonblocking assignments preserve the retiring request's trace.
        if (out_valid && out_ready) begin
            last_a <= req_a;
            last_b <= req_b;
            last_div <= req_div;
            last_data <= out_symbol;
        end

        if (in_ready) begin
            pending <= in_valid;
            if (in_valid) begin
                req_a <= in_a;
                req_b <= in_b;
                req_div <= in_div;
                log_a <= incoming_log_a;
                log_b <= incoming_log_b;
                exp_sum <= exp_op(incoming_log_a, incoming_log_b, in_div);
            end
        end
    end

    wire [WORD_W-1:0] last_expected_exp;
    wire [WORD_W-1:0] last_expected;
    assign last_expected_exp = exp_op(
        log_rom[last_a[FIELD_BITS-1:0]],
        log_rom[last_b[FIELD_BITS-1:0]],
        last_div
    );
    assign last_expected = ((last_a[FIELD_BITS-1:0] == 32'd0) ||
                            (last_b[FIELD_BITS-1:0] == 32'd0))
                           ? 32'd0
                           : antilog_rom[last_expected_exp[FIELD_BITS-1:0]];

    // Global precedence check: an observed completed, non-error division
    // must match the operands shadowed at its earlier input acceptance.
    // last_div records the latest operation, and is not an arming latch.
    always @(posedge clk)
        if (last_div && (last_b[FIELD_BITS-1:0] != 32'd0))
            assert (last_data == last_expected);
endmodule
