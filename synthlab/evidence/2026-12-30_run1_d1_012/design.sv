module netlist_word_endian_queue #(
    parameter integer WORD_WIDTH = 16,
    parameter integer ENTRIES = 8,
    parameter integer PREFETCH_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_WIDTH-1:0] in_word,
    input  wire                  in_reverse,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [WORD_WIDTH-1:0] out_word,
    output wire                  out_reverse,
    output wire [15:0]           o_occupancy,
    output wire [15:0]           o_reversed_occupancy,
    output wire [$clog2(PREFETCH_DEPTH+2)-1:0] o_prefetched,
    output wire [15:0]           o_fetch_pending
);
    // WORD_WIDTH is a positive multiple of eight.
    localparam integer BYTES = WORD_WIDTH / 8;
    localparam [15:0] CAPACITY = ENTRIES;
    localparam [15:0] LAST_INDEX = ENTRIES - 1;
    localparam integer PREFETCH_AW = $clog2(PREFETCH_DEPTH);
    localparam integer SOURCE_AW = (ENTRIES > 1)
        ? $clog2(ENTRIES) : 1;
    localparam [PREFETCH_AW-1:0] PREFETCH_LAST = PREFETCH_DEPTH - 1;
    localparam [PREFETCH_AW:0] PREFETCH_CAPACITY = PREFETCH_DEPTH;

    reg [WORD_WIDTH-1:0] words [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [ENTRIES-1:0] reverse_bits;
    reg [15:0] read_index;
    reg [15:0] write_index;
    reg [15:0] occupancy;
    reg [15:0] reversed_occupancy;
    reg armed;

    reg [WORD_WIDTH-1:0] prefetch_words [0:PREFETCH_DEPTH-1];
    reg [PREFETCH_DEPTH-1:0] prefetch_reverse;
    reg [PREFETCH_AW:0] prefetch_read_ptr;
    reg [PREFETCH_AW:0] prefetch_write_ptr;
    reg [WORD_WIDTH-1:0] delivery_word;
    reg delivery_reverse;
    reg delivery_valid;

    integer init_index;
    initial begin
        valid_bits = {ENTRIES{1'b0}};
        reverse_bits = {ENTRIES{1'b0}};
        read_index = 16'd0;
        write_index = 16'd0;
        occupancy = 16'd0;
        reversed_occupancy = 16'd0;
        armed = 1'b0;
        prefetch_read_ptr = {(PREFETCH_AW+1){1'b0}};
        prefetch_write_ptr = {(PREFETCH_AW+1){1'b0}};
        prefetch_reverse = {PREFETCH_DEPTH{1'b0}};
        delivery_word = {WORD_WIDTH{1'b0}};
        delivery_reverse = 1'b0;
        delivery_valid = 1'b0;
        for (init_index = 0; init_index < PREFETCH_DEPTH; init_index = init_index + 1)
            prefetch_words[init_index] = {WORD_WIDTH{1'b0}};
        for (init_index = 0; init_index < ENTRIES; init_index = init_index + 1)
            words[init_index] = {WORD_WIDTH{1'b0}};
    end

    wire [PREFETCH_AW-1:0] prefetch_raddr;
    wire [PREFETCH_AW-1:0] prefetch_waddr;
    wire prefetch_read_wrap;
    wire prefetch_write_wrap;
    wire prefetch_empty;
    wire prefetch_full;
    wire [PREFETCH_AW:0] prefetch_used;
    wire [PREFETCH_AW:0] buffered_words;
    wire [15:0] prefetch_position;
    wire [SOURCE_AW-1:0] prefetch_index;
    wire delivery_ready;
    wire prefetch_take;
    wire prefetch_fill;

    assign prefetch_raddr = prefetch_read_ptr[PREFETCH_AW-1:0];
    assign prefetch_waddr = prefetch_write_ptr[PREFETCH_AW-1:0];
    assign prefetch_read_wrap = prefetch_read_ptr[PREFETCH_AW];
    assign prefetch_write_wrap = prefetch_write_ptr[PREFETCH_AW];
    assign prefetch_empty = prefetch_read_ptr == prefetch_write_ptr;
    assign prefetch_full = (prefetch_raddr == prefetch_waddr)
        && (prefetch_read_wrap != prefetch_write_wrap);
    assign prefetch_used = (prefetch_read_wrap == prefetch_write_wrap)
        ? ({1'b0, prefetch_waddr} - {1'b0, prefetch_raddr})
        : (PREFETCH_CAPACITY - {1'b0, prefetch_raddr}
            + {1'b0, prefetch_waddr});
    assign buffered_words = prefetch_used
        + {{PREFETCH_AW{1'b0}}, delivery_valid};
    assign prefetch_position = read_index + buffered_words;
    assign prefetch_index = (prefetch_position >= CAPACITY)
        ? prefetch_position - CAPACITY : prefetch_position;
    assign delivery_ready = !delivery_valid || out_ready;
    assign prefetch_take = !prefetch_empty && delivery_ready;
    assign prefetch_fill = !prefetch_full
        && (buffered_words < occupancy)
        && valid_bits[prefetch_index];

    // A full queue conservatively waits until the cycle after a removal.
    assign in_ready = !valid_bits[write_index];
    assign out_valid = delivery_valid;
    assign out_reverse = delivery_reverse;
    assign o_occupancy = occupancy;
    assign o_reversed_occupancy = reversed_occupancy;
    assign o_prefetched = buffered_words;
    assign o_fetch_pending = occupancy - buffered_words;

    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire push_reversed = push && in_reverse;
    wire pop_reversed = pop && reverse_bits[read_index];

    genvar byte_index;
    generate
        for (byte_index = 0; byte_index < BYTES; byte_index = byte_index + 1) begin : output_bytes
            assign out_word[8*byte_index +: 8] = out_reverse
                ? delivery_word[8*(BYTES-1-byte_index) +: 8]
                : delivery_word[8*byte_index +: 8];
        end
    endgenerate

    // Structural tallies of occupied endian-swap registers.
    wire [15:0] occupied_prefix [0:ENTRIES];
    wire [15:0] reversed_prefix [0:ENTRIES];
    wire [15:0] occupied_slots;
    wire [15:0] reversed_slots;
    assign occupied_prefix[0] = 16'd0;
    assign reversed_prefix[0] = 16'd0;

    genvar slot;
    generate
        for (slot = 0; slot < ENTRIES; slot = slot + 1) begin : tallies
            assign occupied_prefix[slot+1] = occupied_prefix[slot]
                + (valid_bits[slot] ? 16'd1 : 16'd0);
            assign reversed_prefix[slot+1] = reversed_prefix[slot]
                + ((valid_bits[slot] && reverse_bits[slot]) ? 16'd1 : 16'd0);
        end
    endgenerate
    assign occupied_slots = occupied_prefix[ENTRIES];
    assign reversed_slots = reversed_prefix[ENTRIES];

    // Keep source slots reserved while their read-ahead copies wait.
    always @(posedge clk) begin
        if (prefetch_fill) begin
            prefetch_words[prefetch_waddr] <= words[prefetch_index];
            prefetch_reverse[prefetch_waddr] <= reverse_bits[prefetch_index];
            if (prefetch_waddr == PREFETCH_LAST)
                prefetch_write_ptr <= {!prefetch_write_wrap, {PREFETCH_AW{1'b0}}};
            else
                prefetch_write_ptr <= prefetch_write_ptr + 1'b1;
        end

        if (prefetch_take) begin
            delivery_word <= prefetch_words[prefetch_raddr];
            delivery_reverse <= prefetch_reverse[prefetch_raddr];
            if (prefetch_raddr == PREFETCH_LAST)
                prefetch_read_ptr <= {!prefetch_read_wrap, {PREFETCH_AW{1'b0}}};
            else
                prefetch_read_ptr <= prefetch_read_ptr + 1'b1;
        end

        if (prefetch_take)
            delivery_valid <= 1'b1;
        else if (pop)
            delivery_valid <= 1'b0;
    end

    always @(posedge clk) begin
        if (push) begin
            words[write_index] <= in_word;
            reverse_bits[write_index] <= in_reverse;
            valid_bits[write_index] <= 1'b1;
            write_index <= (write_index == LAST_INDEX)
                ? 16'd0 : write_index + 16'd1;
            armed <= 1'b1;
        end

        if (pop) begin
            valid_bits[read_index] <= 1'b0;
            read_index <= (read_index == LAST_INDEX)
                ? 16'd0 : read_index + 16'd1;
        end

        case ({push, pop})
            2'b10: occupancy <= occupancy + 16'd1;
            2'b01: occupancy <= occupancy - 16'd1;
            default: occupancy <= occupancy;
        endcase

        case ({push_reversed, pop_reversed})
            2'b10: reversed_occupancy <= reversed_occupancy + 16'd1;
            2'b01: reversed_occupancy <= reversed_occupancy - 16'd1;
            default: reversed_occupancy <= reversed_occupancy;
        endcase
    end

    // Scope begins with the first accepted serialization word.
    always @(posedge clk)
        if (armed)
            assert (occupancy <= CAPACITY);

    always @(posedge clk)
        if (armed)
            assert (reversed_occupancy <= CAPACITY);

    always @(posedge clk)
        if (pop)
            assert ((delivery_word == words[read_index])
                && (delivery_reverse == reverse_bits[read_index]));
endmodule
