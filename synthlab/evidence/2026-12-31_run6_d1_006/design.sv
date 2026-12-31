module endpoint_prefetch_queue #(
    parameter integer DEPTH = 6,
    parameter integer WORD_W = 32,
    parameter integer COUNT_W = 32,
    parameter integer OCC_W = $clog2(DEPTH+1)
) (
    input  wire                  i_clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    input  wire [WORD_W-1:0]     i_word,
    input  wire                  i_pop,
    output wire                  o_ready,
    output wire                  o_empty,
    output wire [WORD_W-1:0]     o_word,
    output reg  [OCC_W-1:0]      o_count,
    output reg  [COUNT_W-1:0]    o_filled_words
);
    reg [WORD_W-1:0] entries [0:DEPTH-1];
    wire push;
    wire pop;
    assign o_ready = (o_count < DEPTH);
    assign o_empty = (o_count == {OCC_W{1'b0}});
    assign o_word = entries[32'd0];
    assign push = i_ce && i_valid && o_ready;
    assign pop = i_ce && i_pop && !o_empty;
    initial begin
        o_count = {OCC_W{1'b0}};
        o_filled_words = {COUNT_W{1'b0}};
        for (integer j = 32'd0; j < DEPTH; j = j + 32'd1)
            entries[j] = {WORD_W{1'b0}};
    end
    always @(posedge i_clk) begin
        if (i_ce) begin
            if (push)
                o_filled_words <= o_filled_words + 1'b1;
            case ({push, pop})
                2'b10: o_count <= o_count + 1'b1;
                2'b01: o_count <= o_count - 1'b1;
                default: begin end
            endcase
            if (pop) begin
                for (integer k = 32'd0; k < DEPTH-32'd1; k = k + 32'd1)
                    entries[k] <= entries[k+32'd1];
                entries[DEPTH-32'd1] <= {WORD_W{1'b0}};
            end
            if (push) begin
                if (pop)
                    entries[o_count-1'b1] <= i_word;
                else
                    entries[o_count] <= i_word;
            end
        end
    end
endmodule

module endpoint_word_shift_fifo #(
    parameter integer DEPTH = 32,
    parameter integer WORD_W = 32,
    parameter integer COUNT_W = 32,
    parameter integer PREFETCH_DEPTH = 6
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
    output wire                  o_near_full,
    output wire                  o_push_ready,
    output wire [$clog2(PREFETCH_DEPTH+1)-1:0] o_prefetch_count,
    output wire [COUNT_W-1:0]    o_prefetched_words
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
    wire prefetch_ready;
    wire retire_output;

    endpoint_prefetch_queue #(
        .DEPTH(PREFETCH_DEPTH), .WORD_W(WORD_W), .COUNT_W(COUNT_W)
    ) prefetch (
        .i_clk(i_clk), .i_ce(i_ce), .i_valid(level != COUNT_ZERO),
        .i_word(words[32'd0]), .i_pop(i_pop),
        .o_ready(prefetch_ready), .o_empty(o_empty), .o_word(o_word),
        .o_count(o_prefetch_count), .o_filled_words(o_prefetched_words)
    );
    assign o_push_ready = i_ce && !o_full;
    assign retire_output = i_ce && i_pop && !o_empty;

    assign pending_words = accepted_words - retired_words;
    assign o_full = (level == CAPACITY);
    assign o_near_empty = (pending_words <= WATERMARK);
    assign o_near_full = (free_credits <= WATERMARK);

    // Main storage refills the output buffer whenever it has room.
    // External pops consume only words already available at the output.
    assign take_push = i_ce && i_push && !o_full;
    assign take_pop = i_ce && prefetch_ready && (level != COUNT_ZERO);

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
            if (retire_output)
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
