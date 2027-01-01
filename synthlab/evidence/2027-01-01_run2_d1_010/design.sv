module route_victim_cache #(
    parameter integer ENTRIES = 8,
    parameter integer TAG_W = 32,
parameter integer DATA_W = 32,
parameter integer CMD_DEPTH = 5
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
output wire                  o_empty,
output wire                  o_cmd_ready,
output wire [$clog2(CMD_DEPTH):0] o_queued_commands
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

   localparam integer CMD_ADDR_W = $clog2(CMD_DEPTH);
   localparam integer CMD_COUNT_W = $clog2(CMD_DEPTH + 1);
   localparam [CMD_ADDR_W-1:0] CMD_LAST = CMD_DEPTH - 1;
   localparam [CMD_ADDR_W:0] CMD_CAPACITY = CMD_DEPTH;
   reg [TAG_W-1:0] cmd_tags [0:CMD_DEPTH-1];
   reg [DATA_W-1:0] cmd_data [0:CMD_DEPTH-1];
   reg cmd_insert [0:CMD_DEPTH-1];
   reg [CMD_ADDR_W:0] cmd_rptr;
   reg [CMD_ADDR_W:0] cmd_wptr;
   reg cmd_stage_valid;
   reg cmd_stage_insert;
   reg [TAG_W-1:0] cmd_stage_tag;
   reg [DATA_W-1:0] cmd_stage_data;
   wire [CMD_ADDR_W-1:0] cmd_read_index;
   wire [CMD_ADDR_W-1:0] cmd_write_index;
   wire [CMD_ADDR_W:0] cmd_distance;
   wire cmd_empty;
   wire cmd_full;
   wire cmd_push;
   wire cmd_commit;
   wire cmd_fetch;
   reg [CMD_DEPTH-1:0] cmd_live;
   reg [CMD_COUNT_W-1:0] cmd_pending_inserts;
   integer cmd_scan;
   integer cmd_init;

   assign cmd_read_index = cmd_rptr[CMD_ADDR_W-1:0];
   assign cmd_write_index = cmd_wptr[CMD_ADDR_W-1:0];
   assign cmd_empty = (cmd_rptr == cmd_wptr);
   assign cmd_full =
       (cmd_read_index == cmd_write_index) &&
       (cmd_rptr[CMD_ADDR_W] != cmd_wptr[CMD_ADDR_W]);
   assign cmd_distance =
       (cmd_rptr[CMD_ADDR_W] == cmd_wptr[CMD_ADDR_W])
       ? ({1'b0, cmd_write_index} - {1'b0, cmd_read_index})
       : (CMD_CAPACITY + {1'b0, cmd_write_index}
                       - {1'b0, cmd_read_index});
   assign o_cmd_ready = i_ce && !cmd_full;
   assign o_queued_commands = cmd_distance;
   assign cmd_push = i_cmd_valid && o_cmd_ready;
   assign cmd_commit = i_ce && cmd_stage_valid;
   assign cmd_fetch = i_ce && !cmd_stage_valid && !cmd_empty;

   always @* begin
       cmd_live = {CMD_DEPTH{1'b0}};
       cmd_pending_inserts = {CMD_COUNT_W{1'b0}};
       for (cmd_scan = 0; cmd_scan < CMD_DEPTH;
            cmd_scan = cmd_scan + 1) begin
           if (cmd_rptr[CMD_ADDR_W] == cmd_wptr[CMD_ADDR_W])
               cmd_live[cmd_scan] =
                   (cmd_scan >= cmd_read_index) &&
                   (cmd_scan < cmd_write_index);
           else
               cmd_live[cmd_scan] =
                   (cmd_scan >= cmd_read_index) ||
                   (cmd_scan < cmd_write_index);
           if (cmd_live[cmd_scan] && cmd_insert[cmd_scan])
               cmd_pending_inserts = cmd_pending_inserts + 1'b1;
       end
   end

   always @(posedge clk) begin
       if (i_ce) begin
           if (cmd_push) begin
               cmd_tags[cmd_write_index] <= i_tag;
               cmd_data[cmd_write_index] <= i_data;
               cmd_insert[cmd_write_index] <= i_insert;
               if (cmd_write_index == CMD_LAST)
                   cmd_wptr <= {!cmd_wptr[CMD_ADDR_W],
                                {CMD_ADDR_W{1'b0}}};
               else
                   cmd_wptr <= cmd_wptr + 1'b1;
           end
           if (cmd_commit) begin
               cmd_stage_valid <= 1'b0;
               if (cmd_read_index == CMD_LAST)
                   cmd_rptr <= {!cmd_rptr[CMD_ADDR_W],
                                {CMD_ADDR_W{1'b0}}};
               else
                   cmd_rptr <= cmd_rptr + 1'b1;
           end else if (cmd_fetch) begin
               cmd_stage_valid <= 1'b1;
               cmd_stage_insert <= cmd_insert[cmd_read_index];
               cmd_stage_tag <= cmd_tags[cmd_read_index];
               cmd_stage_data <= cmd_data[cmd_read_index];
           end
       end
   end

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
tag_lines[j*TAG_W +: TAG_W] == cmd_stage_tag &&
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
       cmd_rptr = {(CMD_ADDR_W+1){1'b0}};
       cmd_wptr = {(CMD_ADDR_W+1){1'b0}};
       cmd_stage_valid = 1'b0;
       cmd_stage_insert = 1'b0;
       cmd_stage_tag = {TAG_W{1'b0}};
       cmd_stage_data = {DATA_W{1'b0}};
       for (cmd_init = 0; cmd_init < CMD_DEPTH;
            cmd_init = cmd_init + 1) begin
           cmd_tags[cmd_init] = {TAG_W{1'b0}};
           cmd_data[cmd_init] = {DATA_W{1'b0}};
           cmd_insert[cmd_init] = 1'b0;
       end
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

   // Commands reserve insert credits when accepted into the queue.
   // Dispatch reads a command in one enabled cycle and executes it in
   // the next; the queue retains ownership until execution completes.
   // Responses identify the executed command. Insertions echo its data
   // and emit overwritten lines on the separate victim output.
   // Lookup hits return their data and remove the matching resident line.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
           if (cmd_push && i_insert)
               alloc_total <= alloc_total + 32'd1;
            o_full_snapshot <=
               ((alloc_total - retire_total - cmd_pending_inserts) == CAPACITY);
           o_response_valid <= cmd_stage_valid;
            o_response_insert <= 1'b0;
            o_response_hit <= 1'b0;
            o_response_tag <= {TAG_W{1'b0}};
            o_response_data <= {DATA_W{1'b0}};
            o_victim_valid <= 1'b0;
            o_victim_tag <= {TAG_W{1'b0}};
            o_victim_data <= {DATA_W{1'b0}};

           if (cmd_stage_valid) begin
               o_response_insert <= cmd_stage_insert;
                o_response_hit <= hit_any;
               o_response_tag <= cmd_stage_tag;

               if (cmd_stage_insert) begin
                   o_response_data <= cmd_stage_data;

                    if (valid_bits[write_index]) begin
                        o_victim_valid <= 1'b1;
                        o_victim_tag <=
                            tag_lines[write_index*TAG_W +: TAG_W];
                        o_victim_data <=
                            data_lines[write_index*DATA_W +: DATA_W];
                    end

                    valid_bits[write_index] <= 1'b1;
                   tag_lines[write_index*TAG_W +: TAG_W] <= cmd_stage_tag;
                   data_lines[write_index*DATA_W +: DATA_W] <= cmd_stage_data;

                    if (!hit_any && free_any) begin
                        used_count <= used_count + 32'd1;
                        free_count <= free_count - 32'd1;
                   end else begin
                       retire_total <= retire_total + 32'd1;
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

   // Execution must preserve the identity and insert payload of the head.
   always @(posedge clk)
       if (pv && $past(cmd_commit))
           assert (o_response_valid &&
                   o_response_tag == $past(cmd_tags[cmd_read_index]) &&
                   o_response_insert == $past(cmd_insert[cmd_read_index]) &&
                   (!o_response_insert ||
                    o_response_data == $past(cmd_data[cmd_read_index])));
endmodule
