module clean_victim_cache #(
    parameter integer ENTRIES = 8,
    parameter integer DATA_W = 8,
    parameter integer TAG_W = 8
) (
    input  wire                  clk,
    input  wire                  i_ce,

    input  wire                  cfg_load,
    input  wire [TAG_W-1:0]      cfg_tag_xor,
    output wire                  cfg_ready,

    input  wire                  cmd_valid,
    output wire                  cmd_ready,
    input  wire                  cmd_store,
    input  wire                  cmd_flush,
    input  wire [TAG_W-1:0]      cmd_tag,
    input  wire [DATA_W-1:0]     cmd_data,

    output wire                  rsp_valid,
    input  wire                  rsp_ready,
    output reg                   rsp_hit,
    output reg  [TAG_W-1:0]      rsp_tag,
    output reg  [DATA_W-1:0]     rsp_data
);
    // Clean-line victim cache, intended for 2 through 16 entries.
    // STORE retains a line and returns its tag/data as an acknowledgement.
    // PROBE is nondestructive and returns the matching line or a miss.
    // FLUSH takes priority over STORE and returns a miss acknowledgement.
    // Clean lines may be discarded on replacement; no writeback is required.
    // Transfers occur only on enabled edges. rsp_valid never depends on ready.

    reg [TAG_W-1:0]  tag_mem  [0:ENTRIES-1];
    reg [DATA_W-1:0] data_mem [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [TAG_W-1:0] tag_xor;

    reg rsp_pending;
    reg [7:0] rsp_index;
    reg before_reuse;
    reg history_valid;

    reg hit_found;
    reg empty_found;
    reg [7:0] hit_index;
    reg [7:0] empty_index;
    wire [7:0] store_index;
    wire [TAG_W-1:0] encoded_tag;
    wire any_valid;

    // One uniqueness check per entry except the last: each compares only
    // against later entries. These are combinational observations, not asserts.
    reg [ENTRIES-2:0] unique_suffix;
    integer search_i;
    integer unique_i;
    integer unique_j;

    assign encoded_tag = cmd_tag ^ tag_xor;
    assign any_valid = |valid_bits;
    assign store_index = hit_found ? hit_index :
                         (empty_found ? empty_index : 8'd0);

    always @(*) begin
        hit_found = 1'b0;
        empty_found = 1'b0;
        hit_index = 8'd0;
        empty_index = 8'd0;
        for (search_i = 0; search_i < ENTRIES; search_i = search_i + 1) begin
            if (!hit_found && valid_bits[search_i] &&
                (tag_mem[search_i] == encoded_tag)) begin
                hit_found = 1'b1;
                hit_index = search_i[7:0];
            end
            if (!empty_found && !valid_bits[search_i]) begin
                empty_found = 1'b1;
                empty_index = search_i[7:0];
            end
        end
    end

    always @(*) begin
        unique_suffix = {(ENTRIES-1){1'b1}};
        for (unique_i = 0; unique_i < ENTRIES-1; unique_i = unique_i + 1) begin
            for (unique_j = unique_i + 1; unique_j < ENTRIES; unique_j = unique_j + 1) begin
                if (valid_bits[unique_i] && valid_bits[unique_j] &&
                    (tag_mem[unique_i] == tag_mem[unique_j]))
                    unique_suffix[unique_i] = 1'b0;
            end
        end
    end

    assign rsp_valid = i_ce && rsp_pending;
    assign cfg_ready = i_ce && !any_valid && !rsp_pending;
    wire cfg_take = cfg_load && cfg_ready;
    assign cmd_ready = i_ce && (!rsp_pending || rsp_ready) && !cfg_take;
    wire cmd_take = cmd_valid && cmd_ready;
    wire rsp_take = rsp_valid && rsp_ready;

    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin: initialize_lines
            initial begin
                tag_mem[g] = {TAG_W{1'b0}};
                data_mem[g] = {DATA_W{1'b0}};
            end
        end
    endgenerate

    initial begin
        valid_bits = {ENTRIES{1'b0}};
        tag_xor = {TAG_W{1'b0}};
        rsp_pending = 1'b0;
        rsp_hit = 1'b0;
        rsp_tag = {TAG_W{1'b0}};
        rsp_data = {DATA_W{1'b0}};
        rsp_index = 8'd0;
        before_reuse = 1'b1;
        history_valid = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            history_valid <= 1'b1;

            if (rsp_take)
                rsp_pending <= 1'b0;

            // Configuration can change only while the cache and response
            // slot are empty; its value remains fixed throughout residency.
            if (cfg_take)
                tag_xor <= cfg_tag_xor;

            if (cmd_take) begin
                rsp_pending <= 1'b1;
                rsp_tag <= cmd_tag;

                if (cmd_flush) begin
                    valid_bits <= {ENTRIES{1'b0}};
                    before_reuse <= 1'b0;
                    rsp_hit <= 1'b0;
                    rsp_data <= {DATA_W{1'b0}};
                end else if (cmd_store) begin
                    tag_mem[store_index] <= encoded_tag;
                    data_mem[store_index] <= cmd_data;
                    valid_bits[store_index] <= 1'b1;
                    rsp_index <= store_index;
                    rsp_hit <= 1'b1;
                    rsp_data <= cmd_data;

                    // The scope ends permanently at the first overwrite,
                    // full-cache replacement, or flush.
                    if (hit_found || !empty_found)
                        before_reuse <= 1'b0;
                end else begin
                    rsp_hit <= hit_found;
                    if (hit_found) begin
                        rsp_index <= hit_index;
                        rsp_data <= data_mem[hit_index];
                    end else begin
                        rsp_data <= {DATA_W{1'b0}};
                    end
                end
            end
        end
    end

    // Before any destructive reuse, a resident tag identifies immutable
    // data, including across distinct responses carrying that same tag.
    always @(posedge clk) begin
        if (history_valid && before_reuse && rsp_pending && rsp_hit &&
            $past(rsp_pending && rsp_hit) && $stable(rsp_tag))
            assert ($stable(rsp_data));
    end
endmodule
