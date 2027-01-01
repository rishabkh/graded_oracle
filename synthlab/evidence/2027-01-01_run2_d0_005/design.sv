module shared_divsqrt_chain #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  close_observation,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire                  in_sqrt,
    input  wire [WORD_W-1:0]     in_operand,
    input  wire [WORD_W-1:0]     in_divisor,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire                  out_sqrt,
    output wire                  out_divide_by_zero,
    output wire [WORD_W-1:0]     out_result,
    output wire [WORD_W-1:0]     out_remainder,
    output logic [WORD_W-1:0]    armed_total,
    output logic [WORD_W-1:0]    started_total,
    output logic [WORD_W-1:0]    completed_total,
    output logic [WORD_W-1:0]    retired_total
);
    // WORD_W is even and at least four. All arithmetic words and counters
    // have WORD_W bits; the default configuration uses 64-bit words.
    localparam logic [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam logic [WORD_W-1:0] WORD_ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam logic [WORD_W-1:0] DIV_CYCLES = WORD_W;
    localparam logic [WORD_W-1:0] ROOT_CYCLES = WORD_W / 2;

    typedef enum logic [1:0] {
        IDLE     = 2'd0,
        ARMED    = 2'd1,
        RUNNING  = 2'd2,
        COMPLETE = 2'd3
    } state_t;

    state_t state;
    logic before_close;
    logic mode_sqrt;
    logic [WORD_W-1:0] partial_remainder;
    logic [WORD_W-1:0] root_quotient;
    logic [WORD_W-1:0] divisor_reg;
    logic [WORD_W-1:0] operand_shift;
    logic [WORD_W-1:0] iterations_left;

    wire [WORD_W-1:0] shifted_remainder;
    wire [WORD_W-1:0] trial_operand;
    wire [WORD_W-1:0] next_remainder;
    wire subtract_digit;

    // Transfers are qualified by i_ce at both interfaces. A stopped unit
    // neither accepts a request nor transfers a completed result.
    assign in_ready = i_ce && (state == IDLE);
    assign out_valid = i_ce && (state == COMPLETE);
    assign out_result = root_quotient;
    assign out_remainder = partial_remainder;
    assign out_sqrt = mode_sqrt;
    assign out_divide_by_zero = out_valid && !mode_sqrt &&
                                (divisor_reg == WORD_ZERO);

    // One shared compare/subtract recurrence consumes one dividend bit
    // for division or one radicand pair for integer square root.
    assign shifted_remainder = mode_sqrt
        ? {partial_remainder[WORD_W-3:0],
           operand_shift[WORD_W-1:WORD_W-2]}
        : {partial_remainder[WORD_W-2:0], operand_shift[WORD_W-1]};

    assign trial_operand = mode_sqrt
        ? {root_quotient[WORD_W-3:0], 2'b01}
        : divisor_reg;

    // The division carry represents the bit shifted beyond the word.
    // Keeping it in the decision avoids a wider remainder register.
    assign subtract_digit = (shifted_remainder >= trial_operand) ||
                            (!mode_sqrt && partial_remainder[WORD_W-1]);
    assign next_remainder = subtract_digit
        ? (shifted_remainder - trial_operand)
        : shifted_remainder;

    initial begin
        state = IDLE;
        before_close = 1'b1;
        mode_sqrt = 1'b0;
        partial_remainder = WORD_ZERO;
        root_quotient = WORD_ZERO;
        divisor_reg = WORD_ZERO;
        operand_shift = WORD_ZERO;
        iterations_left = WORD_ZERO;
        armed_total = WORD_ZERO;
        started_total = WORD_ZERO;
        completed_total = WORD_ZERO;
        retired_total = WORD_ZERO;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // End the observation scope permanently on this event.
            if (close_observation)
                before_close <= 1'b0;

            case (state)
                IDLE: begin
                    if (in_valid) begin
                        state <= ARMED;
                        mode_sqrt <= in_sqrt;
                        divisor_reg <= in_divisor;
                        operand_shift <= in_operand;
                        partial_remainder <= WORD_ZERO;
                        root_quotient <= WORD_ZERO;
                        iterations_left <= in_sqrt ? ROOT_CYCLES : DIV_CYCLES;
                        armed_total <= armed_total + WORD_ONE;
                    end
                end

                ARMED: begin
                    state <= RUNNING;
                    started_total <= started_total + WORD_ONE;
                end

                RUNNING: begin
                    partial_remainder <= next_remainder;
                    root_quotient <= {root_quotient[WORD_W-2:0], subtract_digit};
                    operand_shift <= mode_sqrt
                        ? {operand_shift[WORD_W-3:0], 2'b00}
                        : {operand_shift[WORD_W-2:0], 1'b0};

                    if (iterations_left > WORD_ONE) begin
                        iterations_left <= iterations_left - WORD_ONE;
                    end else begin
                        iterations_left <= WORD_ZERO;
                        state <= COMPLETE;
                        completed_total <= completed_total + WORD_ONE;
                    end
                end

                COMPLETE: begin
                    if (out_ready) begin
                        state <= IDLE;
                        retired_total <= retired_total + WORD_ONE;
                    end
                end
            endcase
        end
    end

    // Unsigned division returns quotient and remainder. Division by zero
    // returns an all-ones quotient and the original operand as remainder.
    // Square root returns floor(sqrt(operand)) and operand minus root squared.
    // The totals expose the arm, start, finish and retirement milestones;
    // their arithmetic intentionally wraps at the word width.
    always @(posedge clk) begin
        if (before_close) begin
            // Starting requires one armed request not yet retired.
            assert ((state != RUNNING) ||
                    (armed_total == (retired_total + WORD_ONE)));

            // Finishing requires both its arm and its start to precede it.
            assert ((state != COMPLETE) ||
                    ((armed_total == (retired_total + WORD_ONE)) &&
                     (started_total == (retired_total + WORD_ONE))));
        end
    end
endmodule
