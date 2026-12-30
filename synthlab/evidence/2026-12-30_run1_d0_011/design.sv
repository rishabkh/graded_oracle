module netlist_word_endian_queue #(
    parameter integer WORD_WIDTH = 16,
    parameter integer ENTRIES = 8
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
    output wire [15:0]           o_reversed_occupancy
);
    // WORD_WIDTH is a positive multiple of eight.
    localparam integer BYTES = WORD_WIDTH / 8;
    localparam [15:0] CAPACITY = ENTRIES;
    localparam [15:0] LAST_INDEX = ENTRIES - 1;

    reg [WORD_WIDTH-1:0] words [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [ENTRIES-1:0] reverse_bits;
    reg [15:0] read_index;
    reg [15:0] write_index;
    reg [15:0] occupancy;
    reg [15:0] reversed_occupancy;
    reg armed;

    integer init_index;
    initial begin
        valid_bits = {ENTRIES{1'b0}};
        reverse_bits = {ENTRIES{1'b0}};
        read_index = 16'd0;
        write_index = 16'd0;
        occupancy = 16'd0;
        reversed_occupancy = 16'd0;
        armed = 1'b0;
        for (init_index = 0; init_index < ENTRIES; init_index = init_index + 1)
            words[init_index] = {WORD_WIDTH{1'b0}};
    end

    // A full queue conservatively waits until the cycle after a removal.
    assign in_ready = !valid_bits[write_index];
    assign out_valid = valid_bits[read_index];
    assign out_reverse = reverse_bits[read_index];
    assign o_occupancy = occupancy;
    assign o_reversed_occupancy = reversed_occupancy;

    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire push_reversed = push && in_reverse;
    wire pop_reversed = pop && reverse_bits[read_index];

    genvar byte_index;
    generate
        for (byte_index = 0; byte_index < BYTES; byte_index = byte_index + 1) begin : output_bytes
            assign out_word[8*byte_index +: 8] = out_reverse
                ? words[read_index][8*(BYTES-1-byte_index) +: 8]
                : words[read_index][8*byte_index +: 8];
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
endmodule
