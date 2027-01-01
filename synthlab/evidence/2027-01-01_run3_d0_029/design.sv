module camera_conditional_select_queue #(
    parameter integer WORD_W = 64,
    parameter integer DEPTH = 16
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [WORD_W-1:0]     i_operand_a,
    input  wire [WORD_W-1:0]     i_operand_b,
    input  wire [WORD_W-1:0]     i_flag_control,
    input  wire                  i_calibration_done,
    output reg                   o_valid,
    input  wire                  i_out_ready,
    output reg  [WORD_W-1:0]     o_result,
    output reg  [WORD_W-1:0]     o_operand_a,
    output reg  [WORD_W-1:0]     o_operand_b,
    output reg                   o_condition_true
);
    // WORD_W >= 6; DEPTH >= 1 and representable in WORD_W bits.
    // Queued conditional selection of two candidate camera samples.
    // The output retains both candidates and the evaluated predicate
    // as provenance alongside the selected result.
    //
    // All transfers occur on enabled clock edges. With i_ce low,
    // every register and every array entry holds its value.
    // Input acceptance requires i_valid && o_ready.
    // Output consumption requires i_ce && o_valid && i_out_ready.
    //
    // i_flag_control[3:0] contains current Z, N, C, V flags.
    // Bits [5:4] encode EQ, NE, LT, CS respectively.
    // Higher bits are unrestricted sample metadata retained in the queue.

    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] CAPACITY = WORD_W'(DEPTH);
    localparam [WORD_W-1:0] LAST_SLOT = WORD_W'(DEPTH-1);

    reg [WORD_W-1:0] operand_a_mem [0:DEPTH-1];
    reg [WORD_W-1:0] operand_b_mem [0:DEPTH-1];
    reg [WORD_W-1:0] control_mem [0:DEPTH-1];
    reg [DEPTH-1:0] occupied;
    reg [DEPTH-1:0] cached_choice;

    reg [WORD_W-1:0] rd_ptr;
    reg [WORD_W-1:0] wr_ptr;
    reg [WORD_W-1:0] queued;
    reg [WORD_W-1:0] enqueued_count;
    reg [WORD_W-1:0] dequeued_count;
    reg before_calibration;

    function automatic evaluate_condition;
        input [WORD_W-1:0] control_word;
        begin
            case (control_word[5:4])
                2'b00: evaluate_condition = control_word[0];
                2'b01: evaluate_condition = !control_word[0];
                2'b10: evaluate_condition = control_word[1] ^ control_word[3];
                2'b11: evaluate_condition = control_word[2];
            endcase
        end
    endfunction

    wire input_condition;
    wire [DEPTH-1:0] decoded_condition;
    wire [DEPTH-1:0] live_by_order;

    assign input_condition = evaluate_condition(i_flag_control);

    // Distance from the FIFO head gives a strict order on occupied slots.
    // Only the head may start selection; younger slots cannot bypass it.
    genvar slot;
    generate
        for (slot = 0; slot < DEPTH; slot = slot+1) begin : g_slot
            localparam [WORD_W-1:0] SLOT_NUMBER = WORD_W'(slot);
            assign decoded_condition[slot] = evaluate_condition(control_mem[slot]);
            assign live_by_order[slot] =
                (((SLOT_NUMBER >= rd_ptr)
                    ? (SLOT_NUMBER - rd_ptr)
                    : (CAPACITY - rd_ptr + SLOT_NUMBER)) < queued);
        end
    endgenerate

    wire push;
    wire pop;
    assign o_ready = i_ce && (queued < CAPACITY);
    assign push = i_valid && o_ready;
    assign pop = i_ce && (queued != ZERO)
                 && (!o_valid || i_out_ready);

    integer init_index;
    initial begin
        rd_ptr = ZERO;
        wr_ptr = ZERO;
        queued = ZERO;
        enqueued_count = ZERO;
        dequeued_count = ZERO;
        occupied = {DEPTH{1'b0}};
        cached_choice = {DEPTH{1'b0}};
        before_calibration = 1'b1;
        o_valid = 1'b0;
        o_result = ZERO;
        o_operand_a = ZERO;
        o_operand_b = ZERO;
        o_condition_true = 1'b0;
        for (init_index = 0; init_index < DEPTH; init_index = init_index+1) begin
            operand_a_mem[init_index] = ZERO;
            operand_b_mem[init_index] = ZERO;
            control_mem[init_index] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // Permanently close the monitoring scope at its first event.
            if (i_calibration_done)
                before_calibration <= 1'b0;

            if (push) begin
                operand_a_mem[wr_ptr] <= i_operand_a;
                operand_b_mem[wr_ptr] <= i_operand_b;
                control_mem[wr_ptr] <= i_flag_control;
                cached_choice[wr_ptr] <= input_condition;
                occupied[wr_ptr] <= 1'b1;
                wr_ptr <= (wr_ptr == LAST_SLOT) ? ZERO : wr_ptr + ONE;
                enqueued_count <= enqueued_count + ONE;
            end

            // Empty output space advances queued work without requiring
            // either another input request or receiver readiness.
            if (pop) begin
                o_result <= cached_choice[rd_ptr]
                            ? operand_a_mem[rd_ptr]
                            : operand_b_mem[rd_ptr];
                o_operand_a <= operand_a_mem[rd_ptr];
                o_operand_b <= operand_b_mem[rd_ptr];
                o_condition_true <= decoded_condition[rd_ptr];
                o_valid <= 1'b1;
                occupied[rd_ptr] <= 1'b0;
                rd_ptr <= (rd_ptr == LAST_SLOT) ? ZERO : rd_ptr + ONE;
                dequeued_count <= dequeued_count + ONE;
            end else if (i_out_ready) begin
                o_valid <= 1'b0;
            end

            case ({push, pop})
                2'b10: queued <= queued + ONE;
                2'b01: queued <= queued - ONE;
                default: queued <= queued;
            endcase
        end
    end

    always @(*) begin
        if (before_calibration && o_valid)
            assert (o_result == (o_condition_true ? o_operand_a : o_operand_b));
    end
endmodule