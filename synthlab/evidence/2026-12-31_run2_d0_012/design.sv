module artifact_word_cache #(
    parameter integer ENTRIES = 16,
    parameter integer DATA_WIDTH = 128,
    parameter integer TAG_WIDTH = 12
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire [1:0]            i_cmd,
    input  wire [TAG_WIDTH-1:0]  i_tag,
    input  wire [DATA_WIDTH-1:0] i_data,
    output wire                 o_result_valid,
    output wire                 o_hit,
    output wire [DATA_WIDTH-1:0] o_read_data,
    output wire                 o_writeback,
    output wire [TAG_WIDTH-1:0]  o_writeback_tag,
    output wire [DATA_WIDTH-1:0] o_writeback_data
);
    // Supported ENTRIES values are positive multiples of four, at least four.
    localparam integer PTR_W = $clog2(ENTRIES);
    localparam integer COUNT_W = $clog2(ENTRIES + 1);
    localparam integer BANK_DEPTH = ENTRIES / 4;
    localparam integer BANK_W = $clog2(BANK_DEPTH + 1);

    localparam [1:0] CMD_LOOKUP     = 2'b00;
    localparam [1:0] CMD_INSTALL    = 2'b01;
    localparam [1:0] CMD_WRITE      = 2'b10;
    localparam [1:0] CMD_INVALIDATE = 2'b11;
    localparam [PTR_W-1:0] LAST_ENTRY = ENTRIES - 1;
    localparam [PTR_W-1:0] PTR_ONE = {{(PTR_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] LINE_LIMIT = ENTRIES;
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [BANK_W-1:0] BANK_LIMIT = BANK_DEPTH;
    localparam [BANK_W-1:0] BANK_ONE = {{(BANK_W-1){1'b0}}, 1'b1};

    reg [ENTRIES-1:0] line_valid;
    reg [ENTRIES-1:0] line_dirty;

    // Packed storage with constant-slice writes: no inferred tag/data memories.
    reg [ENTRIES*TAG_WIDTH-1:0] tag_bits;
    reg [ENTRIES*DATA_WIDTH-1:0] data_bits;

    reg [PTR_W-1:0] replace_ptr;
    reg [BANK_W-1:0] bank0_count, bank1_count;
    reg [BANK_W-1:0] bank2_count, bank3_count;
    reg [COUNT_W-1:0] dirty_total;
    reg armed;

    initial begin
        line_valid = '0;
        line_dirty = '0;
        tag_bits = '0;
        data_bits = '0;
        replace_ptr = '0;
        bank0_count = '0;
        bank1_count = '0;
        bank2_count = '0;
        bank3_count = '0;
        dirty_total = '0;
        armed = 1'b0;
    end

    wire [ENTRIES-1:0] tag_match;
    wire hit = |tag_match;
    wire free_found = |(~line_valid);
    reg [PTR_W-1:0] hit_index;
    reg [PTR_W-1:0] free_index;
    reg [PTR_W-1:0] selected;

    genvar match_entry;
    generate
        for (match_entry = 0; match_entry < ENTRIES;
             match_entry = match_entry + 1) begin : lookup_entries
            assign tag_match[match_entry] =
                line_valid[match_entry] &&
                (tag_bits[match_entry*TAG_WIDTH +: TAG_WIDTH] == i_tag);
        end
    endgenerate

    // Descending traversal gives the lowest matching index final priority.
    // Neither priority encoder reads its own intermediate result.
    integer search_entry;
    always @(*) begin
        hit_index = '0;
        free_index = '0;
        for (search_entry = ENTRIES - 1; search_entry >= 0;
             search_entry = search_entry - 1) begin
            if (tag_match[search_entry])
                hit_index = search_entry;
            if (!line_valid[search_entry])
                free_index = search_entry;
        end

        if (hit)
            selected = hit_index;
        else if (free_found)
            selected = free_index;
        else
            selected = replace_ptr;
    end

    wire modify_line = (i_cmd == CMD_INSTALL) ||
                       (i_cmd == CMD_WRITE) ||
                       ((i_cmd == CMD_INVALIDATE) && hit);
    wire next_valid = (i_cmd != CMD_INVALIDATE);
    wire next_dirty = (i_cmd == CMD_WRITE);

    // Every edge with i_ce high accepts one command. Results and writebacks
    // are combinational responses sampled on that same edge; no command waits
    // for a later request or for receiver readiness.
    // LOOKUP misses return o_hit=0. INSTALL supplies a clean backing word.
    assign o_result_valid = i_ce;
    assign o_hit = hit;
    assign o_read_data = hit ?
        data_bits[hit_index*DATA_WIDTH +: DATA_WIDTH] :
        {DATA_WIDTH{1'b0}};
    assign o_writeback = i_ce && modify_line &&
                         line_valid[selected] && line_dirty[selected] &&
                         ((i_cmd != CMD_WRITE) || !hit);
    assign o_writeback_tag =
        tag_bits[selected*TAG_WIDTH +: TAG_WIDTH];
    assign o_writeback_data =
        data_bits[selected*DATA_WIDTH +: DATA_WIDTH];

    // Every storage update has a statically selected destination slice.
    genvar store_entry;
    generate
        for (store_entry = 0; store_entry < ENTRIES;
             store_entry = store_entry + 1) begin : storage_entries
            localparam [PTR_W-1:0] ENTRY_INDEX = store_entry;
            always @(posedge clk) begin
                if (i_ce && modify_line && (selected == ENTRY_INDEX)) begin
                    line_valid[store_entry] <= next_valid;
                    line_dirty[store_entry] <= next_dirty;
                    if (i_cmd != CMD_INVALIDATE) begin
                        tag_bits[store_entry*TAG_WIDTH +: TAG_WIDTH] <= i_tag;
                        data_bits[store_entry*DATA_WIDTH +: DATA_WIDTH] <= i_data;
                    end
                end
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_cmd == CMD_WRITE)
                armed <= 1'b1;

            if (modify_line) begin
                if (next_dirty != line_dirty[selected]) begin
                    if (next_dirty)
                        dirty_total <= dirty_total + COUNT_ONE;
                    else
                        dirty_total <= dirty_total - COUNT_ONE;

                    if (selected < BANK_DEPTH)
                        bank0_count <= next_dirty ? bank0_count + BANK_ONE
                                                  : bank0_count - BANK_ONE;
                    else if (selected < 2 * BANK_DEPTH)
                        bank1_count <= next_dirty ? bank1_count + BANK_ONE
                                                  : bank1_count - BANK_ONE;
                    else if (selected < 3 * BANK_DEPTH)
                        bank2_count <= next_dirty ? bank2_count + BANK_ONE
                                                  : bank2_count - BANK_ONE;
                    else
                        bank3_count <= next_dirty ? bank3_count + BANK_ONE
                                                  : bank3_count - BANK_ONE;
                end

                if (!hit && (i_cmd != CMD_INVALIDATE)) begin
                    if (selected == LAST_ENTRY)
                        replace_ptr <= '0;
                    else
                        replace_ptr <= selected + PTR_ONE;
                end
            end
        end
    end

    // Combinational population views, not additional state.
    reg [BANK_W-1:0] bank0_population, bank1_population;
    reg [BANK_W-1:0] bank2_population, bank3_population;
    integer population_entry;
    always @(*) begin
        bank0_population = '0;
        bank1_population = '0;
        bank2_population = '0;
        bank3_population = '0;
        for (population_entry = 0; population_entry < BANK_DEPTH;
             population_entry = population_entry + 1) begin
            bank0_population = bank0_population +
                {{(BANK_W-1){1'b0}}, line_dirty[population_entry]};
            bank1_population = bank1_population +
                {{(BANK_W-1){1'b0}}, line_dirty[population_entry + BANK_DEPTH]};
            bank2_population = bank2_population +
                {{(BANK_W-1){1'b0}}, line_dirty[population_entry + 2*BANK_DEPTH]};
            bank3_population = bank3_population +
                {{(BANK_W-1){1'b0}}, line_dirty[population_entry + 3*BANK_DEPTH]};
        end
    end

    wire [COUNT_W-1:0] bank_total =
        {{(COUNT_W-BANK_W){1'b0}}, bank0_count} +
        {{(COUNT_W-BANK_W){1'b0}}, bank1_count} +
        {{(COUNT_W-BANK_W){1'b0}}, bank2_count} +
        {{(COUNT_W-BANK_W){1'b0}}, bank3_count};

    always @(posedge clk) begin
        if (armed)
            assert (dirty_total <= LINE_LIMIT);
    end
endmodule