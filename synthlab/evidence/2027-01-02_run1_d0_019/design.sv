module banked_key_directory #(
    parameter integer ENTRIES = 16,
    parameter integer BANKS = 4,
    parameter integer WORD_W = 8,
    parameter integer COUNT_W = 8
) (
    input  wire                   clk,
    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [1:0]             in_op,
    input  wire [WORD_W-1:0]      in_key,
    output wire                   out_valid,
    input  wire                   out_ready,
    output reg  [WORD_W-1:0]      out_key,
    output reg                    out_hit,
    output reg  [COUNT_W-1:0]     out_bank_count,
    output reg  [COUNT_W-1:0]     total_occupancy
);
    // Supported configurations use a power-of-two BANKS >= 2,
    // ENTRIES divisible by BANKS, and sufficient word/count widths.
    localparam integer SLOTS = ENTRIES / BANKS;
    localparam integer BANK_W = $clog2(BANKS);
    localparam integer SLOT_W = (SLOTS > 1) ? $clog2(SLOTS) : 1;
    localparam [COUNT_W-1:0] ZERO_COUNT = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE_COUNT = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = ENTRIES;
    localparam [1:0] CMD_FIND = 2'b00;
    localparam [1:0] CMD_ADD = 2'b01;
    localparam [1:0] CMD_ERASE = 2'b10;

    typedef enum logic [0:0] {
        IDLE = 1'b0,
        REPLY = 1'b1
    } state_t;
    state_t state;

    reg [WORD_W-1:0] key_mem [0:BANKS-1][0:SLOTS-1];
    reg [SLOTS-1:0] bank_valid [0:BANKS-1];
    reg [COUNT_W-1:0] bank_occupancy [0:BANKS-1];

    wire [BANK_W-1:0] selected_bank = in_key[BANK_W-1:0];
    reg match_found;
    reg free_found;
    reg [SLOT_W-1:0] match_slot;
    reg [SLOT_W-1:0] free_slot;
    integer scan;

    // All slots of only the selected bank are compared in parallel.
    // Priority selection chooses one matching slot and one vacant slot.
    always @(*) begin
        match_found = 1'b0;
        free_found = 1'b0;
        match_slot = {SLOT_W{1'b0}};
        free_slot = {SLOT_W{1'b0}};
        for (scan = 0; scan < SLOTS; scan = scan + 1) begin
            if (!free_found && !bank_valid[selected_bank][scan]) begin
                free_found = 1'b1;
                free_slot = scan[SLOT_W-1:0];
            end
            if (!match_found &&
                (bank_occupancy[selected_bank] != ZERO_COUNT) &&
                bank_valid[selected_bank][scan] &&
                (key_mem[selected_bank][scan] == in_key)) begin
                match_found = 1'b1;
                match_slot = scan[SLOT_W-1:0];
            end
        end
    end

    // A full-bank ADD of a missing key is refused through back-pressure.
    // FIND, ERASE, and duplicate ADD commands can still be accepted.
    assign in_ready = (state == IDLE) &&
                      ((in_op != CMD_ADD) || match_found || free_found);
    assign out_valid = (state == REPLY);

    // Combinational views used by the separately supplied structural facts.
    reg [COUNT_W-1:0] bank_population [0:BANKS-1];
    reg [COUNT_W-1:0] aggregate_count;
    integer pb;
    integer ps;
    always @(*) begin
        aggregate_count = ZERO_COUNT;
        for (pb = 0; pb < BANKS; pb = pb + 1) begin
            bank_population[pb] = ZERO_COUNT;
            for (ps = 0; ps < SLOTS; ps = ps + 1) begin
                bank_population[pb] = bank_population[pb] +
                    {{(COUNT_W-1){1'b0}}, bank_valid[pb][ps]};
            end
            aggregate_count = aggregate_count + bank_occupancy[pb];
        end
    end

    integer ib;
    integer islot;
    initial begin
        state = IDLE;
        out_key = {WORD_W{1'b0}};
        out_hit = 1'b0;
        out_bank_count = ZERO_COUNT;
        total_occupancy = ZERO_COUNT;
        for (ib = 0; ib < BANKS; ib = ib + 1) begin
            bank_valid[ib] = {SLOTS{1'b0}};
            bank_occupancy[ib] = ZERO_COUNT;
            for (islot = 0; islot < SLOTS; islot = islot + 1)
                key_mem[ib][islot] = {WORD_W{1'b0}};
        end
    end

    // Every accepted command produces a response on the next cycle.
    // out_hit describes membership before the operation; the returned
    // bank count describes occupancy after the operation. Opcode 11 is FIND.
    // With in_valid=0 and out_ready=0, every state register holds its value.
    always @(posedge clk) begin
        if (state == IDLE) begin
            if (in_valid && in_ready) begin
                out_key <= in_key;
                out_hit <= match_found;
                out_bank_count <= bank_occupancy[selected_bank];
                state <= REPLY;

                if ((in_op == CMD_ADD) && !match_found) begin
                    key_mem[selected_bank][free_slot] <= in_key;
                    bank_valid[selected_bank][free_slot] <= 1'b1;
                    bank_occupancy[selected_bank] <=
                        bank_occupancy[selected_bank] + ONE_COUNT;
                    total_occupancy <= total_occupancy + ONE_COUNT;
                    out_bank_count <=
                        bank_occupancy[selected_bank] + ONE_COUNT;
                end else if ((in_op == CMD_ERASE) && match_found) begin
                    bank_valid[selected_bank][match_slot] <= 1'b0;
                    bank_occupancy[selected_bank] <=
                        bank_occupancy[selected_bank] - ONE_COUNT;
                    total_occupancy <= total_occupancy - ONE_COUNT;
                    out_bank_count <=
                        bank_occupancy[selected_bank] - ONE_COUNT;
                end
            end
        end else if (state == REPLY) begin
            if (out_valid && out_ready)
                state <= IDLE;
        end
    end

    always @(posedge clk) assert (total_occupancy <= CAPACITY);
endmodule