module serial_command_reservations #(
    parameter integer WORD_BITS = 8,
    parameter integer COUNTER_BITS = 8,
    parameter integer ENTRIES = 5,
    parameter integer COUNT_BITS = $clog2(ENTRIES + 1)
) (
    input  wire                         clk,
    input  wire                         i_valid,
    output wire                         i_ready,
    input  wire [WORD_BITS-1:0]         i_word,
    input  wire [COUNTER_BITS-1:0]      i_span,
    output wire                         o_valid,
    input  wire                         o_ready,
    output wire [WORD_BITS-1:0]         o_word,
    output wire [COUNTER_BITS-1:0]      o_end,
    output reg  [COUNT_BITS-1:0]        o_count,
    output reg  [COUNTER_BITS-1:0]      o_tail,
    output wire [ENTRIES*COUNTER_BITS-1:0] o_ends
);
    localparam [COUNT_BITS-1:0] CAPACITY = ENTRIES;
    reg [WORD_BITS-1:0] words [0:ENTRIES-1];
    reg [COUNTER_BITS-1:0] ends [0:ENTRIES-1];
    wire [COUNTER_BITS-1:0] append_end;
    wire push;
    wire pop;
    integer slot;

    assign i_ready = (o_count < CAPACITY);
    assign o_valid = (o_count != 0);
    assign o_word = words[0];
    assign o_end = ends[0];
    assign append_end = o_tail + i_span;
    assign push = i_valid && i_ready;
    assign pop = o_valid && o_ready;

    initial begin
        o_count = 0;
        o_tail = {COUNTER_BITS{1'b0}};
        for (slot = 0; slot < ENTRIES; slot = slot + 1) begin
            words[slot] = {WORD_BITS{1'b0}};
            ends[slot] = {COUNTER_BITS{1'b0}};
        end
    end

    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : endpoint_status
            assign o_ends[g*COUNTER_BITS +: COUNTER_BITS] = ends[g];
        end
    endgenerate

    always @(posedge clk) begin
        if (pop) begin
            for (slot = 0; slot < ENTRIES-1; slot = slot + 1) begin
                words[slot] <= words[slot+1];
                ends[slot] <= ends[slot+1];
            end
        end
        if (push) begin
            words[o_count - (pop ? 1'b1 : 1'b0)] <= i_word;
            ends[o_count - (pop ? 1'b1 : 1'b0)] <= append_end;
            o_tail <= append_end;
        end
        if (push && !pop)
            o_count <= o_count + 1'b1;
        else if (!push && pop)
            o_count <= o_count - 1'b1;
    end
endmodule

module tagged_serial_emitter #(
    parameter integer WORD_BITS = 8,
    parameter integer COUNTER_BITS = 8,
    parameter integer COMMAND_DEPTH = 5
) (
    input  wire                    clk,
    input  wire                    i_valid,
    output wire                    o_ready,
    input  wire [WORD_BITS-1:0]     i_word,
    input  wire [COUNTER_BITS-1:0]  i_length,
    output wire                    o_valid,
    input  wire                    i_ready,
    output wire                    o_serial,
    output wire [COUNTER_BITS-1:0]  o_remaining,
    output wire [$clog2(COMMAND_DEPTH+1)-1:0] o_queued,
    output wire [COUNTER_BITS-1:0]  o_reserved_end,
    output wire [COUNTER_BITS-1:0]  o_buffered_bits,
    output wire [$clog2(COMMAND_DEPTH+2)-1:0] o_pending_commands
);
    // COUNTER_BITS >= 2 and WORD_BITS must fit in COUNTER_BITS.
    // A command emits its requested low bits, least-significant bit first.
    // Lengths outside 1..WORD_BITS select a complete WORD_BITS-bit word.
    localparam [COUNTER_BITS-1:0] COUNT_ZERO = {COUNTER_BITS{1'b0}};
    localparam [COUNTER_BITS-1:0] COUNT_ONE =
        {{(COUNTER_BITS-1){1'b0}}, 1'b1};
    localparam [COUNTER_BITS-1:0] FRAME_LIMIT = WORD_BITS;

    typedef enum logic [0:0] {
        IDLE = 1'b0,
        SEND = 1'b1
    } state_t;
    state_t state;

    reg [WORD_BITS-1:0] shift_word;
    reg [COUNTER_BITS-1:0] start_tag;
    reg [COUNTER_BITS-1:0] end_tag;

    // Registered carry-save representation of end_tag - start_tag.
    // Each compressor cell is a combinational three-input full adder.
    reg [COUNTER_BITS-1:0] packed_sum;
    reg [COUNTER_BITS-1:0] packed_carry;

    reg in_frame;
    reg bit_tick;
    reg past_valid;

    wire [COUNTER_BITS-1:0] tag_distance;
    wire [COUNTER_BITS-1:0] requested_span;
    wire take_word;
    wire take_bit;
    wire [COUNTER_BITS-1:0] next_start;
    wire [COUNTER_BITS-1:0] next_end;
    wire [COUNTER_BITS-1:0] inverted_next_start;
    wire [COUNTER_BITS-1:0] compressed_sum;
    wire [COUNTER_BITS-1:0] compressed_carry;
    wire [COUNTER_BITS-1:0] shifted_carry;
    wire [COUNTER_BITS:0] decode_carry;
    wire [WORD_BITS-1:0] queued_word;
    wire [COUNTER_BITS-1:0] queued_end;
    wire queued_valid;
    wire [COMMAND_DEPTH*COUNTER_BITS-1:0] queued_ends;


    assign tag_distance = end_tag - start_tag;
    assign requested_span =
        ((i_length != COUNT_ZERO) && (i_length <= FRAME_LIMIT))
        ? i_length : FRAME_LIMIT;

    serial_command_reservations #(
        .WORD_BITS(WORD_BITS),
        .COUNTER_BITS(COUNTER_BITS),
        .ENTRIES(COMMAND_DEPTH)
    ) command_queue (
        .clk(clk), .i_valid(i_valid),
        .i_ready(o_ready),
        .i_word(i_word), .i_span(requested_span),
        .o_valid(queued_valid), .o_ready(state == IDLE),
        .o_word(queued_word), .o_end(queued_end),
        .o_count(o_queued), .o_tail(o_reserved_end),
        .o_ends(queued_ends)
    );

    assign o_buffered_bits = o_reserved_end - end_tag;
    assign o_pending_commands = o_queued + ((state == SEND) ? 1'b1 : 1'b0);
    assign o_valid = (state == SEND) && (o_remaining != COUNT_ZERO);
    assign o_serial = shift_word[0];
    assign take_word = queued_valid && (state == IDLE);
    assign take_bit = o_valid && i_ready;

    // Dispatch opens the next reserved interval. A transmitted bit retires
    // one tag. All tag arithmetic intentionally wraps at COUNTER_BITS.
    assign next_start = take_word ? end_tag : (start_tag + COUNT_ONE);
    assign next_end = take_word ? queued_end : end_tag;
    assign inverted_next_start = ~next_start;

    // Compress next_end + ~next_start + 1 without propagating carries.
    genvar b;
    generate
        for (b = 0; b < COUNTER_BITS; b = b + 1) begin : g_compress
            serial_credit_full_adder u_fa (
                .a(next_end[b]),
                .b(inverted_next_start[b]),
                .cin(COUNT_ONE[b]),
                .sum(compressed_sum[b]),
                .cout(compressed_carry[b])
            );
        end
    endgenerate

    // Resolve the stored carry-save representation with a ripple chain.
    // Its final carry is discarded, giving modular tag subtraction.
    assign shifted_carry = packed_carry << 1'b1;
    assign decode_carry[0] = 1'b0;
    generate
        for (b = 0; b < COUNTER_BITS; b = b + 1) begin : g_decode
            serial_credit_full_adder u_fa (
                .a(packed_sum[b]),
                .b(shifted_carry[b]),
                .cin(decode_carry[b]),
                .sum(o_remaining[b]),
                .cout(decode_carry[b+1])
            );
        end
    endgenerate

    initial begin
        state = IDLE;
        shift_word = {WORD_BITS{1'b0}};
        start_tag = COUNT_ZERO;
        end_tag = COUNT_ZERO;
        packed_sum = ~COUNT_ONE;
        packed_carry = COUNT_ONE;
        in_frame = 1'b0;
        bit_tick = 1'b0;
        past_valid = 1'b0;
    end

    // Queued commands launch whenever the serializer becomes idle.
    // Serial back-pressure freezes the active frame, not command admission.
    // Launch presents the first bit without a receiver-ready pulse.
    always @(posedge clk) begin
        if (take_word || take_bit) begin
            start_tag <= next_start;
            end_tag <= next_end;
            packed_sum <= compressed_sum;
            packed_carry <= compressed_carry;
            past_valid <= 1'b1;
        end

        if (take_word) begin
            state <= SEND;
            shift_word <= queued_word;
            bit_tick <= 1'b0;
            // Q: accepting a command opens a new monitoring window.
            in_frame <= 1'b1;
        end else if (take_bit) begin
            shift_word <= shift_word >> 1'b1;
            bit_tick <= !bit_tick;
            if (o_remaining == COUNT_ONE) begin
                state <= IDLE;
                // R: transferring the final bit closes this window.
                in_frame <= 1'b0;
            end
        end
    end

    // An empty reservation queue must allocate the next contiguous frame.
    always @(posedge clk) begin
        if (i_valid && o_ready && (o_queued == 0))
            assert ((o_reserved_end + requested_span - end_tag) <= FRAME_LIMIT);
    end

    // Inside each command window, a rising transfer marker observes at
    // most FRAME_LIMIT outstanding serial bits.
    always @(posedge clk) begin
        if (past_valid && in_frame && $rose(bit_tick))
            assert (o_remaining <= FRAME_LIMIT);
    end
endmodule

module serial_credit_full_adder (
    input  wire a,
    input  wire b,
    input  wire cin,
    output wire sum,
    output wire cout
);
    assign sum = a ^ b ^ cin;
    assign cout = (a & b) | (a & cin) | (b & cin);
endmodule
