module rom_fill_checksum #(
    parameter integer WORD_WIDTH = 64,
    parameter [WORD_WIDTH-1:0] BLOCK_WORDS = 64'd64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    input  wire [WORD_WIDTH-1:0] in_word,
    output wire                  in_ready,
    output wire                  out_valid,
    output wire [WORD_WIDTH-1:0] out_checksum,
    output wire [WORD_WIDTH-1:0] out_corrections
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

    initial begin
        state = IDLE;
        fill_word = ZERO;
        checksum = NEG_ZERO;
        correction_count = ZERO;
        processed = ZERO;
        remaining = BLOCK_WORDS;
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
                    if (remaining != ZERO) begin
                        checksum <= folded_sum[WORD_WIDTH-1:0];
                        correction_count <= correction_count + carry_events;
                        processed <= processed + ONE;
                        remaining <= remaining - ONE;
                        if (remaining == ONE)
                            state <= DONE;
                    end else begin
                        state <= DONE;
                    end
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
