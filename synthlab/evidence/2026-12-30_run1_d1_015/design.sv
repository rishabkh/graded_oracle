module divide_operand_journal #(
    parameter integer WORD_W = 8,
    parameter integer SLOT_W = 4,
    parameter integer ENTRIES = 7,
    parameter integer PTR_W = (ENTRIES > 1) ? $clog2(ENTRIES) : 1,
    parameter integer CREDIT_W = $clog2(ENTRIES + 1)
) (
    input  wire                         clk,
    input  wire                         i_valid,
    output wire                         i_ready,
    input  wire signed [WORD_W-1:0]      i_dividend,
    input  wire signed [WORD_W-1:0]      i_divisor,
    input  wire [SLOT_W-1:0]             i_slot,
    output wire                         o_valid,
    input  wire                         o_ready,
    output wire signed [WORD_W-1:0]      o_dividend,
    output wire signed [WORD_W-1:0]      o_divisor,
    output wire [SLOT_W-1:0]             o_slot,
    output reg  [PTR_W-1:0]              o_read_ptr,
    output reg  [PTR_W-1:0]              o_write_ptr,
    output reg  [CREDIT_W-1:0]           o_free,
    output wire [ENTRIES*SLOT_W-1:0]     o_slots
);
    localparam [PTR_W-1:0] PTR_ZERO = {PTR_W{1'b0}};
    localparam [PTR_W-1:0] PTR_ONE = {{(PTR_W-1){1'b0}}, 1'b1};
    localparam [PTR_W-1:0] LAST_SLOT = ENTRIES - 1;
    localparam [CREDIT_W-1:0] CREDIT_ONE = {{(CREDIT_W-1){1'b0}}, 1'b1};
    localparam [CREDIT_W-1:0] CAPACITY = ENTRIES;
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    reg [WORD_W-1:0] saved_dividend [0:ENTRIES-1];
    reg [WORD_W-1:0] saved_divisor [0:ENTRIES-1];
    reg [SLOT_W-1:0] slot_tag [0:ENTRIES-1];

    initial begin
        o_read_ptr = PTR_ZERO;
        o_write_ptr = PTR_ZERO;
        o_free = CAPACITY;
    end
    genvar j;
    generate
        for (j = 0; j < ENTRIES; j = j + 1) begin : records
            initial begin
                saved_dividend[j] = WORD_ZERO;
                saved_divisor[j] = WORD_ZERO;
                slot_tag[j] = {SLOT_W{1'b0}};
            end
            assign o_slots[j*SLOT_W +: SLOT_W] = slot_tag[j];
        end
    endgenerate

    assign i_ready = (o_free != {CREDIT_W{1'b0}});
    assign o_valid = (o_free != CAPACITY);
    assign o_dividend = saved_dividend[o_read_ptr];
    assign o_divisor = saved_divisor[o_read_ptr];
    assign o_slot = slot_tag[o_read_ptr];
    wire push = i_valid && i_ready;
    wire pop = o_valid && o_ready;

    always @(posedge clk) begin
        if (push) begin
            saved_dividend[o_write_ptr] <= i_dividend;
            saved_divisor[o_write_ptr] <= i_divisor;
            slot_tag[o_write_ptr] <= i_slot;
            o_write_ptr <= (o_write_ptr == LAST_SLOT)
                ? PTR_ZERO : o_write_ptr + PTR_ONE;
        end
        if (pop)
            o_read_ptr <= (o_read_ptr == LAST_SLOT)
                ? PTR_ZERO : o_read_ptr + PTR_ONE;
        if (push && !pop)
            o_free <= o_free - CREDIT_ONE;
        else if (!push && pop)
            o_free <= o_free + CREDIT_ONE;
    end
endmodule

module signed_divide_result_queue #(
    parameter integer WORD_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer DEPTH = 16,
    parameter integer JOURNAL_DEPTH = 7,
    parameter integer JOURNAL_SLOT_W = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire                       clk,
    input  wire                       i_valid,
    output wire                       i_ready,
    input  wire signed [WORD_W-1:0]    i_dividend,
    input  wire signed [WORD_W-1:0]    i_divisor,
    output wire                       o_valid,
    input  wire                       o_ready,
    output wire signed [WORD_W-1:0]    o_quotient,
    output wire signed [WORD_W-1:0]    o_remainder,
    output wire                       o_divide_by_zero,
    output wire                       o_overflow,
    output wire [COUNT_W-1:0]          o_pending,
    output wire signed [WORD_W-1:0]    o_request_dividend,
    output wire signed [WORD_W-1:0]    o_request_divisor,
    output wire [JOURNAL_SLOT_W-1:0]   o_request_slot
);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam [COUNT_W-1:0] LAST_SLOT = CAPACITY - COUNT_ONE;
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] WORD_ONES = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] SIGNED_MIN = {1'b1, {(WORD_W-1){1'b0}}};
    localparam integer JOURNAL_PTR_W = (JOURNAL_DEPTH > 1) ? $clog2(JOURNAL_DEPTH) : 1;
    localparam integer JOURNAL_CREDIT_W = $clog2(JOURNAL_DEPTH + 1);

    reg [WORD_W-1:0] quotient_mag [0:DEPTH-1];
    reg [WORD_W-1:0] remainder_mag [0:DEPTH-1];
    reg [DEPTH-1:0] quotient_negative;
    reg [DEPTH-1:0] remainder_negative;
    reg [DEPTH-1:0] divide_by_zero;
    reg [DEPTH-1:0] signed_overflow;
    reg [DEPTH-1:0] slot_valid;
    reg [COUNT_W-1:0] read_ptr;
    reg [COUNT_W-1:0] write_ptr;
    reg [COUNT_W-1:0] in_flight;
    reg before_first_exception;
    reg past_valid;

    wire journal_ready;
    wire journal_valid;
    wire [JOURNAL_PTR_W-1:0] journal_read_ptr;
    wire [JOURNAL_PTR_W-1:0] journal_write_ptr;
    wire [JOURNAL_CREDIT_W-1:0] journal_free;
    wire [JOURNAL_CREDIT_W-1:0] journal_used = JOURNAL_DEPTH - journal_free;
    wire [JOURNAL_DEPTH*JOURNAL_SLOT_W-1:0] journal_slots;

    initial begin
        quotient_negative = {DEPTH{1'b0}};
        remainder_negative = {DEPTH{1'b0}};
        divide_by_zero = {DEPTH{1'b0}};
        signed_overflow = {DEPTH{1'b0}};
        slot_valid = {DEPTH{1'b0}};
        read_ptr = COUNT_ZERO;
        write_ptr = COUNT_ZERO;
        in_flight = COUNT_ZERO;
        before_first_exception = 1'b1;
        past_valid = 1'b0;
    end

    // Absolute-value conversion feeding an unsigned combinational divide core.
    wire [WORD_W-1:0] dividend_abs = i_dividend[WORD_W-1]
        ? (~i_dividend + WORD_ONE) : i_dividend;
    wire [WORD_W-1:0] divisor_abs = i_divisor[WORD_W-1]
        ? (~i_divisor + WORD_ONE) : i_divisor;
    wire input_zero = (divisor_abs == WORD_ZERO);
    wire input_overflow = (i_dividend == SIGNED_MIN) &&
                          (i_divisor == WORD_ONES);
    wire [WORD_W-1:0] unsigned_quotient = input_zero
        ? WORD_ONES : dividend_abs / divisor_abs;
    wire [WORD_W-1:0] unsigned_remainder = input_zero
        ? dividend_abs : dividend_abs % divisor_abs;

    assign i_ready = !slot_valid[write_ptr] && journal_ready;
    assign o_valid = slot_valid[read_ptr];
    wire push = i_valid && i_ready;
    wire pop = o_valid && o_ready;

    divide_operand_journal #(
        .WORD_W(WORD_W), .SLOT_W(JOURNAL_SLOT_W),
        .ENTRIES(JOURNAL_DEPTH)
    ) operand_journal (
        .clk(clk),
        .i_valid(i_valid && !slot_valid[write_ptr]), .i_ready(journal_ready),
        .i_dividend(i_dividend), .i_divisor(i_divisor),
        .i_slot(write_ptr[JOURNAL_SLOT_W-1:0]),
        .o_valid(journal_valid), .o_ready(pop),
        .o_dividend(o_request_dividend),
        .o_divisor(o_request_divisor),
        .o_slot(o_request_slot),
        .o_read_ptr(journal_read_ptr), .o_write_ptr(journal_write_ptr),
        .o_free(journal_free), .o_slots(journal_slots)
    );

    // Saved signs perform the signed quotient/remainder fix-up at the head.
    assign o_quotient = divide_by_zero[read_ptr] ? WORD_ONES :
        (quotient_negative[read_ptr]
            ? (~quotient_mag[read_ptr] + WORD_ONE)
            : quotient_mag[read_ptr]);
    assign o_remainder = remainder_negative[read_ptr]
        ? (~remainder_mag[read_ptr] + WORD_ONE)
        : remainder_mag[read_ptr];
    assign o_divide_by_zero = divide_by_zero[read_ptr];
    assign o_overflow = signed_overflow[read_ptr];
    assign o_pending = in_flight;

    // A structural population tally, separate from the transaction counter.
    wire [COUNT_W-1:0] population [0:DEPTH];
    wire [COUNT_W-1:0] live_count = population[DEPTH];
    assign population[0] = COUNT_ZERO;
    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : slots
            initial begin
                quotient_mag[g] = WORD_ZERO;
                remainder_mag[g] = WORD_ZERO;
            end
            assign population[g+1] = population[g] +
                {{(COUNT_W-1){1'b0}}, slot_valid[g]};
        end
    endgenerate

    always @(posedge clk) begin
        if (push) begin
            quotient_mag[write_ptr] <= unsigned_quotient;
            remainder_mag[write_ptr] <= unsigned_remainder;
            quotient_negative[write_ptr] <=
                i_dividend[WORD_W-1] ^ i_divisor[WORD_W-1];
            remainder_negative[write_ptr] <= i_dividend[WORD_W-1];
            divide_by_zero[write_ptr] <= input_zero;
            signed_overflow[write_ptr] <= input_overflow;
            slot_valid[write_ptr] <= 1'b1;
            write_ptr <= (write_ptr == LAST_SLOT)
                ? COUNT_ZERO : write_ptr + COUNT_ONE;
            if (input_zero || input_overflow)
                before_first_exception <= 1'b0;
        end
        if (pop) begin
            slot_valid[read_ptr] <= 1'b0;
            read_ptr <= (read_ptr == LAST_SLOT)
                ? COUNT_ZERO : read_ptr + COUNT_ONE;
        end
        if (push && !pop)
            in_flight <= in_flight + COUNT_ONE;
        else if (!push && pop)
            in_flight <= in_flight - COUNT_ONE;

        // With both handshake-driving inputs low, every register holds.
        if (push || pop)
            past_valid <= 1'b1;
    end

    wire capacity_ok = (in_flight <= CAPACITY);

    always @(posedge clk)
        if (o_valid)
            assert (journal_valid && (o_request_slot == read_ptr));

    // Before the first exceptional request, unchanged output-valid must
    // preserve the occupancy's in-range classification, which must be true.
    always @(posedge clk)
        if (past_valid && before_first_exception && $stable(o_valid))
            assert ($stable(capacity_ok) && capacity_ok);
endmodule