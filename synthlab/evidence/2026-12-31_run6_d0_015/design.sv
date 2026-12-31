module endpoint_word_shift_fifo #(
    parameter integer DEPTH = 32,
    parameter integer WORD_W = 32,
    parameter integer COUNT_W = 32
) (
    input  wire                  i_clk,
    input  wire                  i_ce,
    input  wire                  i_push,
    input  wire                  i_pop,
    input  wire [WORD_W-1:0]     i_word,
    output wire [WORD_W-1:0]     o_word,
    output wire                  o_empty,
    output wire                  o_full,
    output wire                  o_near_empty,
    output wire                  o_near_full
);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam [COUNT_W-1:0] BYTES_PER_WORD = WORD_W / 32'd8;
    localparam [COUNT_W-1:0] BYTE_CAPACITY = CAPACITY * BYTES_PER_WORD;
    localparam [COUNT_W-1:0] WATERMARK = DEPTH / 32'd4;

    reg [WORD_W-1:0] words [0:DEPTH-1];
    reg [COUNT_W-1:0] level;
    reg [COUNT_W-1:0] free_credits;
    reg [COUNT_W-1:0] buffered_bytes;
    reg [COUNT_W-1:0] accepted_words;
    reg [COUNT_W-1:0] retired_words;
    reg pv;

    wire [COUNT_W-1:0] pending_words;
    wire take_push;
    wire take_pop;

    assign pending_words = accepted_words - retired_words;
    assign o_word = words[32'd0];
    assign o_empty = (level == COUNT_ZERO);
    assign o_full = (level == CAPACITY);
    assign o_near_empty = (pending_words <= WATERMARK);
    assign o_near_full = (free_credits <= WATERMARK);

    // Commands are sampled only on enabled edges. Full refuses a push;
    // empty refuses a pop. No ready/valid handshake is used.
    assign take_push = i_ce && i_push && !o_full;
    assign take_pop = i_ce && i_pop && !o_empty;

    initial begin
        level = COUNT_ZERO;
        free_credits = CAPACITY;
        buffered_bytes = COUNT_ZERO;
        accepted_words = COUNT_ZERO;
        retired_words = COUNT_ZERO;
        pv = 1'b0;
        for (integer j = 32'd0; j < DEPTH; j = j + 32'd1)
            words[j] = {WORD_W{1'b0}};
    end

    always @(posedge i_clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            if (take_push)
                accepted_words <= accepted_words + COUNT_ONE;
            if (take_pop)
                retired_words <= retired_words + COUNT_ONE;

            case ({take_push, take_pop})
                2'b10: begin
                    level <= level + COUNT_ONE;
                    free_credits <= free_credits - COUNT_ONE;
                    buffered_bytes <= buffered_bytes + BYTES_PER_WORD;
                end
                2'b01: begin
                    level <= level - COUNT_ONE;
                    free_credits <= free_credits + COUNT_ONE;
                    buffered_bytes <= buffered_bytes - BYTES_PER_WORD;
                end
                default: begin
                    // Simultaneous transfer or idle preserves occupancy.
                end
            endcase

            if (take_pop) begin
                for (integer k = 32'd0; k < DEPTH-32'd1; k = k + 32'd1)
                    words[k] <= words[k+32'd1];
                words[DEPTH-32'd1] <= {WORD_W{1'b0}};
            end

            if (take_push) begin
                if (take_pop)
                    words[level-COUNT_ONE] <= i_word;
                else
                    words[level] <= i_word;
            end
        end
    end

    // Previous-cycle congestion and current starvation must never coexist.
    // With one-word transfers and separated watermarks, a legal queue
    // cannot traverse that occupancy gap in one clock.
    always @(posedge i_clk)
        if (pv)
            assert (!($past(o_near_full) && o_near_empty));
endmodule
