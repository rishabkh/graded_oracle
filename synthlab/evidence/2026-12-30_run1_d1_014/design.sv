module netlist_word_integrity_patrol #(
    parameter integer WORD_WIDTH = 16,
    parameter integer ENTRIES = 8,
    parameter integer BANKS = 4
) (
    input wire clk,
    input wire push,
    input wire pop,
    input wire [15:0] push_index,
    input wire [15:0] pop_index,
    input wire [WORD_WIDTH-1:0] push_word,
    input wire [WORD_WIDTH-1:0] pop_word,
    input wire [WORD_WIDTH-1:0] scan_word,
    output reg [((ENTRIES > 1) ? $clog2(ENTRIES) : 1)-1:0] scan_index,
    output wire [BANKS*WORD_WIDTH-1:0] bank_parity,
    output wire [BANKS*WORD_WIDTH-1:0] scan_partial,
    output wire scan_done,
    output reg fault
);
    localparam integer SCAN_WIDTH = (ENTRIES > 1) ? $clog2(ENTRIES) : 1;
    localparam [SCAN_WIDTH-1:0] LAST_SLOT = ENTRIES - 1;
    reg [WORD_WIDTH-1:0] parity [0:BANKS-1];
    reg [WORD_WIDTH-1:0] partial [0:BANKS-1];
    wire step = push || pop;
    assign scan_done = step && (scan_index == LAST_SLOT);
    integer init_bank;
    initial begin
        scan_index = {SCAN_WIDTH{1'b0}};
        for (init_bank = 0; init_bank < BANKS; init_bank = init_bank + 1) begin
            parity[init_bank] = {WORD_WIDTH{1'b0}};
            partial[init_bank] = {WORD_WIDTH{1'b0}};
        end
    end
    genvar bank;
    generate
        for (bank = 0; bank < BANKS; bank = bank + 1) begin : status
            assign bank_parity[bank*WORD_WIDTH +: WORD_WIDTH] = parity[bank];
            assign scan_partial[bank*WORD_WIDTH +: WORD_WIDTH] = partial[bank];
        end
    endgenerate
    integer check_bank;
    always @(*) begin
        fault = 1'b0;
        for (check_bank = 0; check_bank < BANKS; check_bank = check_bank + 1)
            if (scan_done && ((partial[check_bank]
                ^ ((scan_index % BANKS == check_bank)
                    ? scan_word : {WORD_WIDTH{1'b0}})) != parity[check_bank]))
                fault = 1'b1;
    end
    integer update_bank;
    always @(posedge clk) begin
        for (update_bank = 0; update_bank < BANKS; update_bank = update_bank + 1) begin
            parity[update_bank] <= parity[update_bank]
                ^ ((push && push_index % BANKS == update_bank) ? push_word : {WORD_WIDTH{1'b0}})
                ^ ((pop && pop_index % BANKS == update_bank) ? pop_word : {WORD_WIDTH{1'b0}});
            if (step) begin
                if (scan_index == LAST_SLOT)
                    partial[update_bank] <= {WORD_WIDTH{1'b0}};
                else
                    partial[update_bank] <= partial[update_bank]
                        ^ ((scan_index % BANKS == update_bank) ? scan_word : {WORD_WIDTH{1'b0}})
                        ^ ((push && push_index <= scan_index && push_index % BANKS == update_bank)
                            ? push_word : {WORD_WIDTH{1'b0}})
                        ^ ((pop && pop_index <= scan_index && pop_index % BANKS == update_bank)
                            ? pop_word : {WORD_WIDTH{1'b0}});
            end
        end
        if (step)
            scan_index <= (scan_index == LAST_SLOT)
                ? {SCAN_WIDTH{1'b0}} : scan_index + 1'b1;
    end
endmodule

module netlist_word_endian_queue #(
    parameter integer WORD_WIDTH = 16,
    parameter integer ENTRIES = 8,
    parameter integer CHECK_BANKS = 4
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
    output wire                  o_check_fault,
    output wire                  o_check_done,
    output wire [CHECK_BANKS*WORD_WIDTH-1:0] o_check_parity,
    output wire [CHECK_BANKS*WORD_WIDTH-1:0] o_check_partial,
    output wire [((ENTRIES > 1) ? $clog2(ENTRIES) : 1)-1:0] o_check_cursor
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

    wire [WORD_WIDTH-1:0] check_scan_word = valid_bits[o_check_cursor]
        ? words[o_check_cursor] : {WORD_WIDTH{1'b0}};
    netlist_word_integrity_patrol #(
        .WORD_WIDTH(WORD_WIDTH), .ENTRIES(ENTRIES), .BANKS(CHECK_BANKS)
    ) integrity (
        .clk(clk), .push(push), .pop(pop),
        .push_index(write_index), .pop_index(read_index),
        .push_word(in_word), .pop_word(words[read_index]),
        .scan_word(check_scan_word), .scan_index(o_check_cursor),
        .bank_parity(o_check_parity), .scan_partial(o_check_partial),
        .scan_done(o_check_done), .fault(o_check_fault)
    );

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

    always @(posedge clk)
        if (o_check_done)
            assert (!o_check_fault);
endmodule
