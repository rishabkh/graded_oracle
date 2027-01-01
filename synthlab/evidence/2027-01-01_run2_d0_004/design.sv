module route_victim_cache #(
    parameter integer ENTRIES = 8,
    parameter integer TAG_W = 32,
    parameter integer DATA_W = 32
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_cmd_valid,
    input  wire                  i_insert,
    input  wire [TAG_W-1:0]      i_tag,
    input  wire [DATA_W-1:0]     i_data,
    output reg                   o_response_valid,
    output reg                   o_response_insert,
    output reg                   o_response_hit,
    output reg  [TAG_W-1:0]      o_response_tag,
    output reg  [DATA_W-1:0]     o_response_data,
    output reg                   o_victim_valid,
    output reg  [TAG_W-1:0]      o_victim_tag,
    output reg  [DATA_W-1:0]     o_victim_data,
    output reg                   o_full_snapshot,
    output wire                  o_empty
);
    localparam [31:0] CAPACITY = ENTRIES;
    localparam [31:0] LAST_SLOT = CAPACITY - 32'd1;

    // Recently evicted routing-cache lines, searched fully associatively.
    reg [ENTRIES-1:0] valid_bits;
    reg [(ENTRIES*TAG_W)-1:0] tag_lines;
    reg [(ENTRIES*DATA_W)-1:0] data_lines;

    // Independent allocation, retirement, occupancy and credit ledgers.
    reg [31:0] alloc_total;
    reg [31:0] retire_total;
    reg [31:0] used_count;
    reg [31:0] free_count;
    reg [31:0] replacement_ptr;
    reg pv;

    reg hit_any;
    reg free_any;
    reg [31:0] hit_index;
    reg [31:0] free_index;
    reg [31:0] write_index;
    reg [31:0] invalid_count;
    integer j;

    assign o_empty = (valid_bits == {ENTRIES{1'b0}});

    always @* begin
        hit_any = 1'b0;
        free_any = 1'b0;
        hit_index = 32'd0;
        free_index = 32'd0;
        invalid_count = 32'd0;
        for (j = 32'd0; j < ENTRIES; j = j + 32'd1) begin
            if (!valid_bits[j]) begin
                invalid_count = invalid_count + 32'd1;
                if (!free_any) begin
                    free_any = 1'b1;
                    free_index = j;
                end
            end
            if (valid_bits[j] &&
                tag_lines[j*TAG_W +: TAG_W] == i_tag &&
                !hit_any) begin
                hit_any = 1'b1;
                hit_index = j;
            end
        end
        if (hit_any)
            write_index = hit_index;
        else if (free_any)
            write_index = free_index;
        else
            write_index = replacement_ptr;
    end

    initial begin
        valid_bits = {ENTRIES{1'b0}};
        tag_lines = {(ENTRIES*TAG_W){1'b0}};
        data_lines = {(ENTRIES*DATA_W){1'b0}};
        alloc_total = 32'd0;
        retire_total = 32'd0;
        used_count = 32'd0;
        free_count = CAPACITY;
        replacement_ptr = 32'd0;
        pv = 1'b0;
        o_response_valid = 1'b0;
        o_response_insert = 1'b0;
        o_response_hit = 1'b0;
        o_response_tag = {TAG_W{1'b0}};
        o_response_data = {DATA_W{1'b0}};
        o_victim_valid = 1'b0;
        o_victim_tag = {TAG_W{1'b0}};
        o_victim_data = {DATA_W{1'b0}};
        o_full_snapshot = 1'b0;
    end

    // Fixed-latency command interface, with no ready/backpressure handshake.
    // Every command on an enabled edge is accepted and produces a response
    // immediately after that edge. Outputs are sampled on enabled cycles.
    // Insert responses echo the accepted line. Any overwritten resident line
    // is simultaneously emitted on the separate victim output.
    // Lookup responses return hit/data and remove a hit from this cache.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            o_full_snapshot <=
                ((alloc_total - retire_total) == CAPACITY);
            o_response_valid <= i_cmd_valid;
            o_response_insert <= 1'b0;
            o_response_hit <= 1'b0;
            o_response_tag <= {TAG_W{1'b0}};
            o_response_data <= {DATA_W{1'b0}};
            o_victim_valid <= 1'b0;
            o_victim_tag <= {TAG_W{1'b0}};
            o_victim_data <= {DATA_W{1'b0}};

            if (i_cmd_valid) begin
                o_response_insert <= i_insert;
                o_response_hit <= hit_any;
                o_response_tag <= i_tag;

                if (i_insert) begin
                    o_response_data <= i_data;

                    if (valid_bits[write_index]) begin
                        o_victim_valid <= 1'b1;
                        o_victim_tag <=
                            tag_lines[write_index*TAG_W +: TAG_W];
                        o_victim_data <=
                            data_lines[write_index*DATA_W +: DATA_W];
                    end

                    valid_bits[write_index] <= 1'b1;
                    tag_lines[write_index*TAG_W +: TAG_W] <= i_tag;
                    data_lines[write_index*DATA_W +: DATA_W] <= i_data;

                    if (!hit_any && free_any) begin
                        alloc_total <= alloc_total + 32'd1;
                        used_count <= used_count + 32'd1;
                        free_count <= free_count - 32'd1;
                    end

                    if (!hit_any && !free_any) begin
                        if (replacement_ptr == LAST_SLOT)
                            replacement_ptr <= 32'd0;
                        else
                            replacement_ptr <= replacement_ptr + 32'd1;
                    end
                end else if (hit_any) begin
                    o_response_data <=
                        data_lines[hit_index*DATA_W +: DATA_W];
                    valid_bits[hit_index] <= 1'b0;
                    retire_total <= retire_total + 32'd1;
                    used_count <= used_count - 32'd1;
                    free_count <= free_count + 32'd1;
                end
            end
        end
    end

    // Absence: the full-status response must never coincide with an empty
    // cache in the corresponding previous-cycle occupancy snapshot.
    always @(posedge clk)
        if (pv && $past(i_ce))
            assert (!(o_full_snapshot && $past(o_empty)));
endmodule
