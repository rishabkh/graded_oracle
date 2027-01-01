module descriptor_stack_engine #(
    parameter integer WORD_W = 32,
parameter integer ENTRIES = 64,
parameter integer AUDIT_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  i_close_scope,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [1:0]            i_kind,
    input  wire [WORD_W-1:0]     i_relative,
    input  wire [WORD_W-1:0]     i_word,
    output wire                  o_valid,
    input  wire                  i_ready,
    output wire [WORD_W-1:0]     o_word,
output wire [1:0]            o_kind,
output wire                  o_audit_ready,
output wire                  o_audit_valid,
output wire                  o_audit_first,
output wire                  o_audit_last,
output wire                  o_audit_bit,
output wire [1:0]            o_audit_kind,
output wire [WORD_W-1:0]     o_audit_sequence,
output wire [WORD_W-1:0]     o_audit_signature,
output wire [WORD_W-1:0]     o_audit_completed,
output wire [$clog2(AUDIT_DEPTH+2)-1:0] o_audit_pending
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(32'd1);
    localparam [WORD_W-1:0] ENTRY_COUNT = WORD_W'(ENTRIES);
    localparam [WORD_W-1:0] LAST_ENTRY = ENTRY_COUNT - ONE;

    localparam [1:0] CMD_PUSH    = 2'b00;
    localparam [1:0] CMD_POP     = 2'b01;
    localparam [1:0] CMD_PEEK    = 2'b10;
    localparam [1:0] CMD_REPLACE = 2'b11;

    localparam [1:0] TAG_EMPTY   = 2'b00;
    localparam [1:0] TAG_VALID   = 2'b01;
    localparam [1:0] TAG_ARMED   = 2'b10;
    localparam [1:0] TAG_STARTED = 2'b11;

    // Circular, stack-organized descriptor register file. Relative address
    // zero denotes the top; larger relative addresses denote older entries.
    // Nonempty tags also record the active command's execution stage.
    reg [WORD_W-1:0] registers [0:ENTRIES-1];
    reg [1:0] tags [0:ENTRIES-1];
    reg [WORD_W-1:0] top;
    reg [WORD_W-1:0] level;

    reg busy;
    reg finish_pending;
    reg before_close;
    reg [WORD_W-1:0] active_slot;
    reg [1:0] cached_tag;
    reg [1:0] saved_kind;
    reg [WORD_W-1:0] saved_word;
    reg [WORD_W-1:0] result_word;

    // Event ledger for the serial arm/start/finish protocol. Arithmetic is
    // modular; only one command can be outstanding, including its response.
    reg [WORD_W-1:0] arm_count;
    reg [WORD_W-1:0] start_count;
    reg [WORD_W-1:0] finish_count;

    // Completion receipts decouple command execution from a narrow trace
    // connection. The trace sink samples every enabled valid bit.
    localparam integer AUDIT_AW = (AUDIT_DEPTH > 1) ? $clog2(AUDIT_DEPTH) : 1;
    localparam integer AUDIT_CW = $clog2(AUDIT_DEPTH + 1);
    localparam integer AUDIT_HW = $clog2(AUDIT_DEPTH + 2);
    localparam integer AUDIT_BIT_W = (WORD_W > 1)
                                    ? $clog2(WORD_W + 1) : 1;
    localparam [AUDIT_AW-1:0] AUDIT_LAST = AUDIT_DEPTH - 1;
    localparam [AUDIT_AW:0] AUDIT_CAPACITY = AUDIT_DEPTH;
    localparam [AUDIT_BIT_W-1:0] AUDIT_BIT_COUNT = WORD_W;

    reg [WORD_W-1:0] audit_words [0:AUDIT_DEPTH-1];
    reg [WORD_W-1:0] audit_serial [0:AUDIT_DEPTH-1];
    reg [1:0] audit_kinds [0:AUDIT_DEPTH-1];
    reg [AUDIT_AW:0] audit_wr;
    reg [AUDIT_AW:0] audit_rd;
    reg audit_busy;
    reg [WORD_W-1:0] audit_shift;
    reg [WORD_W-1:0] audit_work;
    reg [WORD_W-1:0] audit_signature;
    reg [WORD_W-1:0] audit_count;
    reg [1:0] audit_kind;
    reg [AUDIT_BIT_W-1:0] audit_bits_left;
    reg audit_parity;

    wire [AUDIT_AW-1:0] audit_wr_index;
    wire [AUDIT_AW-1:0] audit_rd_index;
    wire audit_empty;
    wire audit_full;
    wire audit_finish_offer;
    wire audit_push;
    wire audit_take;
    wire audit_step;
    wire audit_done;
    wire [AUDIT_AW:0] audit_distance;
    wire [AUDIT_CW-1:0] audit_used;
    wire [AUDIT_HW-1:0] audit_held;
    wire [WORD_W-1:0] audit_next_signature;

    wire [WORD_W-1:0] push_slot;
    wire [WORD_W-1:0] relative_slot;
    wire [WORD_W-1:0] selected_slot;
    wire command_legal;
    wire arm_event;
    wire start_event;
    wire finish_event;
    wire retire_event;

    assign push_slot = (top == LAST_ENTRY) ? ZERO : top + ONE;
    assign relative_slot = (top >= i_relative)
                         ? top - i_relative
                         : ENTRY_COUNT - (i_relative - top);
    assign selected_slot = (i_kind == CMD_PUSH) ? push_slot
                         : (i_kind == CMD_POP)  ? top
                         : relative_slot;

    assign command_legal = (i_kind == CMD_PUSH)
                         ? (level < ENTRY_COUNT)
                         : (i_kind == CMD_POP)
                         ? (level != ZERO)
                         : ((level != ZERO) && (i_relative < level));

    // Clock enable pauses both interfaces as well as every state register.
    // Invalid stack accesses and commands offered while busy are refused.
    assign o_ready = i_ce && !busy && command_legal;
    assign o_valid = i_ce && finish_pending;
    assign o_word = result_word;
    assign o_kind = saved_kind;

    assign arm_event = i_valid && o_ready;
    assign start_event = i_ce && busy && !finish_pending
                       && (cached_tag == TAG_ARMED);
    assign finish_event = audit_finish_offer && o_audit_ready;
    assign retire_event = o_valid && i_ready;

    assign audit_wr_index = audit_wr[AUDIT_AW-1:0];
    assign audit_rd_index = audit_rd[AUDIT_AW-1:0];
    assign audit_empty = (audit_wr == audit_rd);
    assign audit_full = (audit_wr[AUDIT_AW] != audit_rd[AUDIT_AW]) &&
                        (audit_wr_index == audit_rd_index);
    assign audit_distance = (audit_wr[AUDIT_AW] == audit_rd[AUDIT_AW])
        ? ({1'b0, audit_wr_index} - {1'b0, audit_rd_index})
        : (AUDIT_CAPACITY + {1'b0, audit_wr_index}
                          - {1'b0, audit_rd_index});
    assign audit_used = audit_distance;
    assign audit_held = audit_used + audit_busy;

    assign o_audit_ready = i_ce && !audit_full;
    assign audit_finish_offer = busy && !finish_pending &&
                                (cached_tag == TAG_STARTED);
    assign audit_push = finish_event;
    assign audit_take = i_ce && !audit_empty && !audit_busy;
    assign audit_step = i_ce && audit_busy;
    assign audit_done = audit_step && (audit_bits_left == 0);

    // A frame carries the result bits followed by an even-parity bit.
    // Kind and sequence are sideband fields held throughout that frame.
    assign o_audit_valid = audit_step;
    assign o_audit_first = audit_step && (audit_bits_left == AUDIT_BIT_COUNT);
    assign o_audit_last = audit_done;
    assign o_audit_bit = (audit_bits_left == 0) ? audit_parity : audit_shift[WORD_W-1];
    assign o_audit_kind = audit_kind;
    assign o_audit_sequence = audit_busy
                            ? audit_count + ONE : audit_count;
    assign o_audit_signature = audit_signature;
    assign o_audit_completed = audit_count;
    assign o_audit_pending = audit_held;
    assign audit_next_signature =
        ((audit_work << 1) | (audit_work >> (WORD_W - 1))) ^
        (o_audit_bit ? ONE : ZERO);

    initial begin
        audit_wr = 0;
        audit_rd = 0;
        audit_busy = 1'b0;
        audit_shift = ZERO;
        audit_work = ZERO;
        audit_signature = ZERO;
        audit_count = ZERO;
        audit_kind = CMD_PUSH;
        audit_bits_left = 0;
        audit_parity = 1'b0;
        for (integer a = 0; a < AUDIT_DEPTH; a = a + 1) begin
            audit_words[a] = ZERO;
            audit_serial[a] = ZERO;
            audit_kinds[a] = CMD_PUSH;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            audit_wr <= 0;
            audit_rd <= 0;
            audit_busy <= 1'b0;
            audit_shift <= ZERO;
            audit_work <= ZERO;
            audit_signature <= ZERO;
            audit_count <= ZERO;
            audit_kind <= CMD_PUSH;
            audit_bits_left <= 0;
            audit_parity <= 1'b0;
            for (integer a = 0; a < AUDIT_DEPTH; a = a + 1) begin
                audit_words[a] <= ZERO;
                audit_serial[a] <= ZERO;
                audit_kinds[a] <= CMD_PUSH;
            end
        end else if (i_ce) begin
            // Store the receipt before publishing the normal response.
            // Full backpressure leaves the command's STARTED state intact.
            if (audit_push) begin
                audit_words[audit_wr_index] <= result_word;
                audit_serial[audit_wr_index] <= finish_count + ONE;
                audit_kinds[audit_wr_index] <= saved_kind;
                if (audit_wr_index == AUDIT_LAST)
                    audit_wr <= {~audit_wr[AUDIT_AW], {AUDIT_AW{1'b0}}};
                else
                    audit_wr <= audit_wr + 1'b1;
            end

            // The formatter owns its active record until its parity bit
            // is emitted; FIFO reads never depend on normal response ready.
            if (audit_take) begin
                audit_shift <= audit_words[audit_rd_index];
                audit_work <= audit_signature ^ audit_serial[audit_rd_index] ^
                              WORD_W'(audit_kinds[audit_rd_index]);
                audit_kind <= audit_kinds[audit_rd_index];
                audit_bits_left <= AUDIT_BIT_COUNT;
                audit_parity <= 1'b0;
                audit_busy <= 1'b1;
                if (audit_rd_index == AUDIT_LAST)
                    audit_rd <= {~audit_rd[AUDIT_AW], {AUDIT_AW{1'b0}}};
                else
                    audit_rd <= audit_rd + 1'b1;
            end

            if (audit_step) begin
                audit_work <= audit_next_signature;
                if (audit_bits_left != 0) begin
                    audit_shift <= audit_shift << 1;
                    audit_parity <= audit_parity ^ audit_shift[WORD_W-1];
                    audit_bits_left <= audit_bits_left - 1'b1;
                end else begin
                    audit_busy <= 1'b0;
                    audit_signature <= audit_next_signature;
                    audit_count <= audit_count + ONE;
                end
            end
        end
    end

    // The next frame must consume the oldest consecutive receipt.
    always @(posedge clk) begin
        if (audit_take)
            assert (audit_serial[audit_rd_index] == audit_count + ONE);
    end


    initial begin
        for (integer n = 0; n < ENTRIES; n = n + 1) begin
            registers[n] = ZERO;
            tags[n] = TAG_EMPTY;
        end
        top = LAST_ENTRY;
        level = ZERO;
        busy = 1'b0;
        finish_pending = 1'b0;
        before_close = 1'b1;
        active_slot = ZERO;
        cached_tag = TAG_EMPTY;
        saved_kind = CMD_PUSH;
        saved_word = ZERO;
        result_word = ZERO;
        arm_count = ZERO;
        start_count = ZERO;
        finish_count = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (integer n = 0; n < ENTRIES; n = n + 1) begin
                registers[n] <= ZERO;
                tags[n] <= TAG_EMPTY;
            end
            top <= LAST_ENTRY;
            level <= ZERO;
            busy <= 1'b0;
            finish_pending <= 1'b0;
            before_close <= 1'b1;
            active_slot <= ZERO;
            cached_tag <= TAG_EMPTY;
            saved_kind <= CMD_PUSH;
            saved_word <= ZERO;
            result_word <= ZERO;
            arm_count <= ZERO;
            start_count <= ZERO;
            finish_count <= ZERO;
        end else if (i_ce) begin
            // The first close event permanently ends the checking scope.
            if (i_close_scope)
                before_close <= 1'b0;

            // ARM: reserve the addressed stack register and capture the
            // complete command. No subsequent input is needed to execute it.
            if (arm_event) begin
                busy <= 1'b1;
                active_slot <= selected_slot;
                saved_kind <= i_kind;
                saved_word <= i_word;
                tags[selected_slot] <= TAG_ARMED;
                cached_tag <= TAG_ARMED;
                arm_count <= arm_count + ONE;
            end

            // START: perform the register-file operation. PUSH echoes the
            // inserted descriptor; POP/PEEK return the addressed descriptor;
            // REPLACE returns the old descriptor and installs the new one.
            if (start_event) begin
                tags[active_slot] <= TAG_STARTED;
                cached_tag <= TAG_STARTED;
                start_count <= start_count + ONE;
                case (saved_kind)
                    CMD_PUSH: begin
                        registers[active_slot] <= saved_word;
                        result_word <= saved_word;
                        top <= active_slot;
                        level <= level + ONE;
                    end
                    CMD_POP: begin
                        result_word <= registers[active_slot];
                        top <= (top == ZERO) ? LAST_ENTRY : top - ONE;
                        level <= level - ONE;
                    end
                    CMD_PEEK: begin
                        result_word <= registers[active_slot];
                    end
                    CMD_REPLACE: begin
                        result_word <= registers[active_slot];
                        registers[active_slot] <= saved_word;
                    end
                endcase
            end

            // FINISH publishes a response without consulting receiver ready.
            if (finish_event) begin
                finish_pending <= 1'b1;
                finish_count <= finish_count + ONE;
            end

            // Keep the response and reservation until the receiver takes it.
            if (retire_event) begin
                finish_pending <= 1'b0;
                busy <= 1'b0;
                if (saved_kind == CMD_POP) begin
                    tags[active_slot] <= TAG_EMPTY;
                    cached_tag <= TAG_EMPTY;
                end else begin
                    tags[active_slot] <= TAG_VALID;
                    cached_tag <= TAG_VALID;
                end
            end
        end
    end

    // Before the first close event, every observed FINISH must have matching
    // preceding ARM and START receipts. Serialization identifies the command.
    assert property (!(before_close && o_valid) ||
                     ((arm_count == finish_count) &&
                      (start_count == finish_count)));
endmodule
