module sdram_return_select_fifo #(
    parameter integer WORD_W  = 32'd64,
    parameter integer COUNT_W = 32'd64,
parameter integer ENTRIES = 32'd2,
parameter integer STAGE_DEPTH = 32'd4
) (
    input  wire                         clk,
    input  wire                         in_valid,
    output wire                         in_ready,
    input  wire [WORD_W-32'd1:32'd0]     in_word,
    output wire                         out_valid,
    input  wire                         out_ready,
output wire [WORD_W-32'd1:32'd0]     out_word,
output reg  [WORD_W-32'd1:32'd0]     pending_xor,
output wire [$clog2(ENTRIES + STAGE_DEPTH + 32'd1)-32'd1:32'd0]
                                    buffered_count
);
    // ENTRIES >= 1; COUNT_W must represent ENTRIES.
    localparam [COUNT_W-32'd1:32'd0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-32'd1:32'd0] ONE =
        {{(COUNT_W-32'd1){1'b0}}, 1'b1};
    localparam [COUNT_W-32'd1:32'd0] ENTRY_COUNT = ENTRIES;
    localparam [COUNT_W-32'd1:32'd0] LAST_SLOT = ENTRY_COUNT - ONE;
localparam integer STAGE_PTR_W = $clog2(STAGE_DEPTH);
localparam [STAGE_PTR_W-1:0] STAGE_LAST = STAGE_DEPTH - 1;
localparam [STAGE_PTR_W:0] STAGE_CAPACITY = STAGE_DEPTH;

    reg [WORD_W-32'd1:32'd0] bank_words [32'd0:ENTRIES-32'd1];
    reg [COUNT_W-32'd1:32'd0] read_sel;
    reg [COUNT_W-32'd1:32'd0] write_sel;
    reg [COUNT_W-32'd1:32'd0] occupancy;
    reg full;
    reg window;
    reg pv;

// Fall-through capture absorbs return bursts before the bank multiplexer.
reg [WORD_W-32'd1:32'd0] stage_words [0:STAGE_DEPTH-1];
reg [STAGE_PTR_W:0] stage_read;
reg [STAGE_PTR_W:0] stage_write;
wire stage_empty = (stage_read == stage_write);
wire stage_full =
    (stage_read[STAGE_PTR_W-1:0] == stage_write[STAGE_PTR_W-1:0]) &&
    (stage_read[STAGE_PTR_W] != stage_write[STAGE_PTR_W]);
wire [STAGE_PTR_W:0] stage_used =
    (stage_read[STAGE_PTR_W] == stage_write[STAGE_PTR_W])
    ? (stage_write[STAGE_PTR_W-1:0] - stage_read[STAGE_PTR_W-1:0])
    : (STAGE_DEPTH + stage_write[STAGE_PTR_W-1:0] - stage_read[STAGE_PTR_W-1:0]);
wire accept = in_valid && in_ready;
assign buffered_count = occupancy + stage_used;

    wire empty = !full && (read_sel == write_sel);
assign in_ready = !stage_full || push;
    assign out_valid = !empty;

wire push = !full && (!stage_empty || in_valid);
    wire pop = out_valid && out_ready;
wire bypass = stage_empty && push;
wire stage_push = accept && !bypass;
wire stage_pop = push && !stage_empty;
wire [WORD_W-32'd1:32'd0] bank_input = stage_empty
    ? in_word : stage_words[stage_read[STAGE_PTR_W-1:0]];

    // Registered-select multiplexer over the retained return words.
    // Its select code is captured only on the read-load strobe.
    wire read_select_load = pop;
    wire [COUNT_W-32'd1:32'd0] read_select_code =
        (read_sel == LAST_SLOT) ? ZERO : (read_sel + ONE);
    wire [COUNT_W-32'd1:32'd0] write_select_code =
        (write_sel == LAST_SLOT) ? ZERO : (write_sel + ONE);
    assign out_word = bank_words[read_sel];

    // Q: first acceptance of a new nonempty interval.
    // R: consumption of the final word without a replacement.
    wire scope_open = push && !window;
    wire scope_close = pop && !push && (occupancy == ONE);

    integer slot;
    initial begin
        read_sel = ZERO;
        write_sel = ZERO;
        occupancy = ZERO;
        full = 1'b0;
        window = 1'b0;
        pv = 1'b0;
stage_read = 0;
stage_write = 0;
pending_xor = {WORD_W{1'b0}};
for (slot = 0; slot < STAGE_DEPTH; slot = slot + 1)
    stage_words[slot] = {WORD_W{1'b0}};
        for (slot = 32'd0; slot < ENTRIES; slot = slot + 32'd1)
            bank_words[slot] = {WORD_W{1'b0}};
    end

    always @(posedge clk) begin
        if (push) begin
bank_words[write_sel] <= bank_input;
            write_sel <= write_select_code;
        end

        if (read_select_load)
            read_sel <= read_select_code;

        if (push && !pop) begin
            occupancy <= occupancy + ONE;
            full <= (write_select_code == read_sel);
        end else if (pop && !push) begin
            occupancy <= occupancy - ONE;
            full <= 1'b0;
        end

        if (scope_open)
            window <= 1'b1;
        else if (scope_close)
            window <= 1'b0;

        // Event-gated history validity preserves the all-state idle condition.
        if (push || pop)
            pv <= 1'b1;
    end

always @(posedge clk) begin
    if (stage_push) begin
        stage_words[stage_write[STAGE_PTR_W-1:0]] <= in_word;
        if (stage_write[STAGE_PTR_W-1:0] == STAGE_LAST)
            stage_write <= {~stage_write[STAGE_PTR_W], {STAGE_PTR_W{1'b0}}};
        else
            stage_write <= stage_write + 1'b1;
    end
    if (stage_pop) begin
        if (stage_read[STAGE_PTR_W-1:0] == STAGE_LAST)
            stage_read <= {~stage_read[STAGE_PTR_W], {STAGE_PTR_W{1'b0}}};
        else
            stage_read <= stage_read + 1'b1;
    end
    case ({accept, pop})
        2'b10: pending_xor <= pending_xor ^ in_word;
        2'b01: pending_xor <= pending_xor ^ out_word;
        2'b11: pending_xor <= pending_xor ^ in_word ^ out_word;
        default: pending_xor <= pending_xor;
    endcase
end

// A completed drain leaves no outstanding-data signature.
always @(posedge clk) begin
    if (pv && empty && stage_empty)
        assert (pending_xor == {WORD_W{1'b0}});
end

    // During each latched window, check the previous cycle's occupancy.
    always @(posedge clk) begin
        if (pv && window)
            assert ($past(occupancy) <= ENTRY_COUNT);
    end
endmodule
