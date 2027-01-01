module key_directory_audit #(
    parameter integer DEPTH = 6,
    parameter integer WORD_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer QW = $clog2(DEPTH + 1),
    parameter integer BIT_W = (WORD_W > 1) ? $clog2(WORD_W) : 1
) (
    input wire clk,
    input wire s_valid,
    output wire s_ready,
    input wire [WORD_W-1:0] s_key,
    input wire [1:0] s_op,
    input wire s_add, s_erase,
    output wire serial_valid, serial_last, serial_bit,
    output wire [1:0] serial_op,
    output reg [QW-1:0] used, pending_adds, pending_erases,
    output reg [COUNT_W-1:0] done_adds, done_erases,
    output reg [DEPTH-1:0] add_flags, erase_flags
);
    reg [WORD_W-1:0] key_fifo [0:DEPTH-1];
    reg [1:0] op_fifo [0:DEPTH-1];
    reg [BIT_W-1:0] phase;
    wire pop = serial_valid && serial_last;
    wire push = s_valid && s_ready;
    wire [QW-1:0] push_index = used - pop;
    assign s_ready = (used < DEPTH) || pop;
    assign serial_valid = (used != 0);
    assign serial_last = serial_valid && (phase == WORD_W-1);
    assign serial_bit = key_fifo[0][phase];
    assign serial_op = op_fifo[0];
    integer j;
    initial begin
        used = {QW{1'b0}};
        pending_adds = {QW{1'b0}};
        pending_erases = {QW{1'b0}};
        done_adds = {COUNT_W{1'b0}};
        done_erases = {COUNT_W{1'b0}};
        add_flags = {DEPTH{1'b0}};
        erase_flags = {DEPTH{1'b0}};
        phase = {BIT_W{1'b0}};
        for (j = 0; j < DEPTH; j = j + 1) begin
            key_fifo[j] = {WORD_W{1'b0}};
            op_fifo[j] = 2'b00;
        end
    end
    always @(posedge clk) begin
        case ({push, pop})
            2'b10: used <= used + 1'b1;
            2'b01: used <= used - 1'b1;
            default: used <= used;
        endcase
        pending_adds <= pending_adds + (push && s_add) -
                        (pop && add_flags[0]);
        pending_erases <= pending_erases + (push && s_erase) -
                          (pop && erase_flags[0]);
        if (pop && add_flags[0]) done_adds <= done_adds + 1'b1;
        if (pop && erase_flags[0]) done_erases <= done_erases + 1'b1;
        if (serial_valid) begin
            if (serial_last) phase <= {BIT_W{1'b0}};
            else phase <= phase + 1'b1;
        end
        if (pop) begin
            for (j = 0; j < DEPTH-1; j = j + 1) begin
                key_fifo[j] <= key_fifo[j+1];
                op_fifo[j] <= op_fifo[j+1];
            end
            add_flags <= add_flags >> 1;
            erase_flags <= erase_flags >> 1;
        end
        if (push) begin
            key_fifo[push_index] <= s_key;
            op_fifo[push_index] <= s_op;
            add_flags[push_index] <= s_add;
            erase_flags[push_index] <= s_erase;
        end
    end
endmodule

module banked_key_directory #(
    parameter integer AUDIT_DEPTH = 6,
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
    output reg  [COUNT_W-1:0]     total_occupancy,
    output wire                   audit_valid, audit_last, audit_bit,
    output wire [1:0]             audit_op,
    output wire [$clog2(AUDIT_DEPTH+1)-1:0] audit_used, audit_pending_adds, audit_pending_erases,
    output wire [COUNT_W-1:0]     audit_done_adds, audit_done_erases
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
    wire directory_ready = (state == IDLE) &&
                           ((in_op != CMD_ADD) || match_found || free_found);
    wire audit_ready;
    wire [AUDIT_DEPTH-1:0] audit_add_flags, audit_erase_flags;
    reg [COUNT_W-1:0] audit_add_population, audit_erase_population;
    integer ai;
    key_directory_audit #(.DEPTH(AUDIT_DEPTH), .WORD_W(WORD_W),
                          .COUNT_W(COUNT_W)) audit_unit (
        .clk(clk),
        .s_valid(in_valid && directory_ready), .s_ready(audit_ready),
        .s_key(in_key), .s_op(in_op),
        .s_add((in_op == CMD_ADD) && !match_found),
        .s_erase((in_op == CMD_ERASE) && match_found),
        .serial_valid(audit_valid), .serial_last(audit_last),
        .serial_bit(audit_bit), .serial_op(audit_op),
        .used(audit_used), .pending_adds(audit_pending_adds),
        .pending_erases(audit_pending_erases), .done_adds(audit_done_adds),
        .done_erases(audit_done_erases), .add_flags(audit_add_flags),
        .erase_flags(audit_erase_flags)
    );
    always @(*) begin
        audit_add_population = ZERO_COUNT;
        audit_erase_population = ZERO_COUNT;
        for (ai = 0; ai < AUDIT_DEPTH; ai = ai + 1) begin
            if (ai < audit_used) begin
                audit_add_population = audit_add_population +
                    {{(COUNT_W-1){1'b0}}, audit_add_flags[ai]};
                audit_erase_population = audit_erase_population +
                    {{(COUNT_W-1){1'b0}}, audit_erase_flags[ai]};
            end
        end
    end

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
    assign in_ready = directory_ready && audit_ready;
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
    // The directory can hold while the audit serializer drains independently.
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
    always @(posedge clk) assert (!audit_valid ||
        (audit_done_adds + audit_add_population ==
         total_occupancy + audit_done_erases + audit_erase_population));
endmodule