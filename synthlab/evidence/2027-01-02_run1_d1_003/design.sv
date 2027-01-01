module rom_fill_checksum #(
    parameter integer WORD_WIDTH = 64,
parameter [WORD_WIDTH-1:0] BLOCK_WORDS = 64'd64,
parameter integer AUDIT_DEPTH = 8
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    input  wire [WORD_WIDTH-1:0] in_word,
    output wire                  in_ready,
    output wire                  out_valid,
    output wire [WORD_WIDTH-1:0] out_checksum,
output wire [WORD_WIDTH-1:0] out_corrections,
output wire [$clog2(AUDIT_DEPTH):0] queued_words,
output wire                  audit_busy,
output wire                  out_audit_valid,
output wire [WORD_WIDTH-1:0] out_audit_carry
);
    // Each accepted command checksums BLOCK_WORDS repetitions of in_word.
    // The result interface is an unbackpressured completion strobe:
    // the receiver samples both result words whenever out_valid is high.
    // i_ce qualifies both interfaces and freezes all registers when low.
    localparam [WORD_WIDTH-1:0] ZERO = {WORD_WIDTH{1'b0}};
    localparam [WORD_WIDTH-1:0] ONE = {{(WORD_WIDTH-1){1'b0}}, 1'b1};
    localparam [WORD_WIDTH-1:0] NEG_ZERO = {WORD_WIDTH{1'b1}};

    typedef enum logic [1:0] {
        IDLE = 2'b00,
        RUN  = 2'b01,
        DONE = 2'b10
    } state_t;

    state_t state;
    reg [WORD_WIDTH-1:0] fill_word;
    reg [WORD_WIDTH-1:0] checksum;
    reg [WORD_WIDTH-1:0] correction_count;
    reg [WORD_WIDTH-1:0] processed;
    reg [WORD_WIDTH-1:0] remaining;

// Stream carry records in full bursts, with a short burst at block end.
localparam integer AUDIT_AW = $clog2(AUDIT_DEPTH);
reg [WORD_WIDTH-1:0] audit_fifo [0:AUDIT_DEPTH-1];
reg [AUDIT_AW:0] audit_wr;
reg [AUDIT_AW:0] audit_rd;
reg audit_active;
reg audit_valid;
reg [WORD_WIDTH-1:0] audit_word;
wire [AUDIT_AW:0] audit_used;
wire audit_empty;
wire audit_full;
wire repeat_valid;
wire repeat_ready;
wire audit_push;
wire audit_pop;
integer audit_index;

    // Stateless one's-complement end-around-carry adder.
    wire [WORD_WIDTH:0] raw_sum;
    wire [WORD_WIDTH:0] folded_sum;
    wire [WORD_WIDTH-1:0] carry_events;

    assign raw_sum = {1'b0, checksum} + {1'b0, fill_word};
    assign folded_sum = {1'b0, raw_sum[WORD_WIDTH-1:0]}
                      + {{WORD_WIDTH{1'b0}}, raw_sum[WORD_WIDTH]};

    // A carry at either addition boundary is counted. For two operands,
    // the first carry and the folding carry cannot both occur.
    assign carry_events = {{(WORD_WIDTH-1){1'b0}}, raw_sum[WORD_WIDTH]}
                        + {{(WORD_WIDTH-1){1'b0}}, folded_sum[WORD_WIDTH]};

    assign in_ready = i_ce && (state == IDLE);
    assign out_valid = i_ce && (state == DONE);
    assign out_checksum = checksum;
    assign out_corrections = correction_count;

assign audit_used = audit_wr - audit_rd;
assign audit_empty = (audit_wr == audit_rd);
assign audit_full = (audit_wr ==
                     {~audit_rd[AUDIT_AW], audit_rd[AUDIT_AW-1:0]});
assign repeat_valid = (state == RUN) && (remaining != ZERO);
assign repeat_ready = i_ce && !audit_active && !audit_full;
assign audit_push = repeat_valid && repeat_ready;
assign audit_pop = i_ce && (state == RUN)
                 && audit_active && !audit_empty;
assign queued_words = audit_used;
assign audit_busy = audit_active;
assign out_audit_valid = i_ce && audit_valid;
assign out_audit_carry = audit_word;

    initial begin
        state = IDLE;
        fill_word = ZERO;
        checksum = NEG_ZERO;
        correction_count = ZERO;
        processed = ZERO;
        remaining = BLOCK_WORDS;
audit_wr = 0;
audit_rd = 0;
audit_active = 1'b0;
audit_valid = 1'b0;
audit_word = ZERO;
for (audit_index = 0; audit_index < AUDIT_DEPTH; audit_index = audit_index + 1)
    audit_fifo[audit_index] = ZERO;
    end

always @(posedge clk) begin
    if (i_ce) begin
        audit_valid <= audit_pop;
        if (state == IDLE)
            audit_active <= 1'b0;
        if (audit_push) begin
            audit_fifo[audit_wr[AUDIT_AW-1:0]] <= carry_events;
            audit_wr <= audit_wr + 1'b1;
            if ((audit_used == AUDIT_DEPTH-1) || (remaining == ONE))
                audit_active <= 1'b1;
        end
        if (audit_pop) begin
            audit_word <= audit_fifo[audit_rd[AUDIT_AW-1:0]];
            audit_rd <= audit_rd + 1'b1;
            if (audit_used == 1)
                audit_active <= 1'b0;
        end
    end
end

    always @(posedge clk) begin
        if (i_ce) begin
            case (state)
                IDLE: begin
                    if (in_valid && in_ready) begin
                        fill_word <= in_word;
                        // All ones is the negative-zero representation.
                        checksum <= NEG_ZERO;
                        correction_count <= ZERO;
                        processed <= ZERO;
                        remaining <= BLOCK_WORDS;
                        state <= RUN;
                    end
                end
                RUN: begin
                    // Progress needs neither another command nor a reader.
if (audit_push) begin
    checksum <= folded_sum[WORD_WIDTH-1:0];
    remaining <= remaining - ONE;
end
// Audit transfers retire the corresponding correction deltas.
if (audit_valid) begin
    correction_count <= correction_count + audit_word;
    processed <= processed + ONE;
end
if (remaining == ZERO && audit_empty && !audit_valid)
    state <= DONE;
                end
                DONE: begin
                    state <= IDLE;
                end
                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end

    always @(posedge clk)
        if (state == RUN || state == DONE)
            assert (correction_count <= BLOCK_WORDS);
endmodule
