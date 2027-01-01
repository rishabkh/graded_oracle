module prefix_table_monitor #(
    parameter integer WORD_W = 16,
    parameter integer ENTRIES = 32,
    parameter integer ADDR_W = $clog2(ENTRIES)
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_begin_window,
    input  wire i_end_window,
    input  wire i_cfg_valid,
    input  wire i_cfg_delete,
    input  wire [ADDR_W-1:0] i_cfg_index,
    input  wire [WORD_W-1:0] i_cfg_prefix,
    input  wire [WORD_W-1:0] i_cfg_length,
    input  wire i_lookup,
    input  wire [WORD_W-1:0] i_lookup_key,
    output reg  o_lookup_valid,
    output reg  o_lookup_found,
    output reg  [ADDR_W-1:0] o_lookup_index,
    output wire [WORD_W-1:0] o_entry_count,
    output wire [(4*WORD_W)-1:0] o_bank_counts
);
    // ENTRIES is a power of two, at least four. Four physical banks
    // divide the default 32-entry table into eight-entry groups.
    localparam integer BANK_DEPTH = ENTRIES / 4;
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] MAX_LENGTH = WORD_W;
    localparam [WORD_W-1:0] ENTRY_BOUND = ENTRIES;

    reg [WORD_W-1:0] prefix_mem [0:ENTRIES-1];
    reg [WORD_W-1:0] length_mem [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [WORD_W-1:0] entry_count;
    reg [WORD_W-1:0] bank_live0, bank_live1;
    reg [WORD_W-1:0] bank_live2, bank_live3;
    reg window_open;

    function automatic [WORD_W-1:0] pop_bank;
        input [BANK_DEPTH-1:0] bits;
        integer p;
        begin
            pop_bank = ZERO;
            for (p = 0; p < BANK_DEPTH; p = p + 1)
                pop_bank = pop_bank + {{(WORD_W-1){1'b0}}, bits[p]};
        end
    endfunction

    // Each population signal depends on only one eight-entry bank.
    wire [WORD_W-1:0] bank_population0;
    wire [WORD_W-1:0] bank_population1;
    wire [WORD_W-1:0] bank_population2;
    wire [WORD_W-1:0] bank_population3;
    assign bank_population0 = pop_bank(valid_bits[0*BANK_DEPTH +: BANK_DEPTH]);
    assign bank_population1 = pop_bank(valid_bits[1*BANK_DEPTH +: BANK_DEPTH]);
    assign bank_population2 = pop_bank(valid_bits[2*BANK_DEPTH +: BANK_DEPTH]);
    assign bank_population3 = pop_bank(valid_bits[3*BANK_DEPTH +: BANK_DEPTH]);

    function automatic [WORD_W-1:0] prefix_mask;
        input [WORD_W-1:0] n;
        begin
            if (n == ZERO)
                prefix_mask = ZERO;
            else if (n >= MAX_LENGTH)
                prefix_mask = {WORD_W{1'b1}};
            else
                prefix_mask = {WORD_W{1'b1}} << (MAX_LENGTH - n);
        end
    endfunction

    // Length words are stored verbatim. Values above WORD_W are
    // supported table contents but are ineligible for matching.
    wire [ENTRIES-1:0] match_vec;
    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : parallel_compare
            wire [WORD_W-1:0] mask;
            assign mask = prefix_mask(length_mem[g]);
            assign match_vec[g] = valid_bits[g]
                && (length_mem[g] <= MAX_LENGTH)
                && ((i_lookup_key & mask) == (prefix_mem[g] & mask));
        end
    endgenerate

    reg winner_found;
    reg [ADDR_W-1:0] winner_index;
    reg [WORD_W-1:0] winner_length;
    integer search;
    always @(*) begin
        winner_found = 1'b0;
        winner_index = {ADDR_W{1'b0}};
        winner_length = ZERO;
        for (search = 0; search < ENTRIES; search = search + 1) begin
            if (match_vec[search]
                && (!winner_found || length_mem[search] > winner_length)) begin
                winner_found = 1'b1;
                winner_index = search[ADDR_W-1:0];
                winner_length = length_mem[search];
            end
        end
    end

    wire old_valid = valid_bits[i_cfg_index];
    wire adding = i_cfg_valid && !i_cfg_delete && !old_valid;
    wire removing = i_cfg_valid && i_cfg_delete && old_valid;
    wire [1:0] cfg_bank = i_cfg_index / BANK_DEPTH;

    assign o_entry_count = entry_count;
    assign o_bank_counts = {bank_live3, bank_live2, bank_live1, bank_live0};

    integer init_index;
    initial begin
        valid_bits = {ENTRIES{1'b0}};
        entry_count = ZERO;
        bank_live0 = ZERO;
        bank_live1 = ZERO;
        bank_live2 = ZERO;
        bank_live3 = ZERO;
        window_open = 1'b0;
        o_lookup_valid = 1'b0;
        o_lookup_found = 1'b0;
        o_lookup_index = {ADDR_W{1'b0}};
        for (init_index = 0; init_index < ENTRIES; init_index = init_index + 1) begin
            prefix_mem[init_index] = ZERO;
            length_mem[init_index] = ZERO;
        end
    end

    // Every enabled edge accepts both offered operations. Configuration
    // writes intentionally replace the addressed slot; deletion is idempotent.
    // A simultaneous lookup observes the table before that edge's write.
    // Each lookup produces its result immediately after its accepting edge,
    // independently of subsequent inputs. All state freezes when i_ce is low.
    always @(posedge clk) begin
        if (i_ce) begin
            if (i_end_window)
                window_open <= 1'b0;
            else if (i_begin_window)
                window_open <= 1'b1;

            o_lookup_valid <= i_lookup;
            if (i_lookup) begin
                o_lookup_found <= winner_found;
                o_lookup_index <= winner_index;
            end

            if (i_cfg_valid) begin
                if (i_cfg_delete) begin
                    valid_bits[i_cfg_index] <= 1'b0;
                end else begin
                    valid_bits[i_cfg_index] <= 1'b1;
                    prefix_mem[i_cfg_index] <= i_cfg_prefix;
                    length_mem[i_cfg_index] <= i_cfg_length;
                end
            end

            if (adding) begin
                entry_count <= entry_count + ONE;
                case (cfg_bank)
                    2'd0: bank_live0 <= bank_live0 + ONE;
                    2'd1: bank_live1 <= bank_live1 + ONE;
                    2'd2: bank_live2 <= bank_live2 + ONE;
                    2'd3: bank_live3 <= bank_live3 + ONE;
                endcase
            end else if (removing) begin
                entry_count <= entry_count - ONE;
                case (cfg_bank)
                    2'd0: bank_live0 <= bank_live0 - ONE;
                    2'd1: bank_live1 <= bank_live1 - ONE;
                    2'd2: bank_live2 <= bank_live2 - ONE;
                    2'd3: bank_live3 <= bank_live3 - ONE;
                endcase
            end
        end
    end

    always @(*) begin
        if (window_open)
            assert (entry_count <= ENTRY_BOUND);
    end
endmodule