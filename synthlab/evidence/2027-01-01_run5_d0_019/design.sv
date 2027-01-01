module descriptor_stack_engine #(
    parameter integer WORD_W = 32,
    parameter integer ENTRIES = 64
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
    output wire [1:0]            o_kind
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
    assign finish_event = i_ce && busy && !finish_pending
                        && (cached_tag == TAG_STARTED);
    assign retire_event = o_valid && i_ready;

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
