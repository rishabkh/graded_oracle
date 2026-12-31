module write_combine_deadline #(
    parameter integer ENTRIES   = 32'd12,
    parameter integer WORD_BITS = 32'd32,
parameter integer ADDR_BITS = 32'd32,
parameter integer WB_DEPTH  = 32'd4
) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     i_ce,

    input  wire                     in_valid,
    output wire                     in_ready,
    input  wire [ADDR_BITS-1:0]     in_line_addr,
    input  wire [WORD_BITS-1:0]     in_data,
    input  wire [WORD_BITS/8-1:0]   in_byte_en,

    output wire                     out_valid,
    output wire [ADDR_BITS-1:0]     out_line_addr,
    output wire [WORD_BITS-1:0]     out_data,
    output wire [WORD_BITS/8-1:0]   out_byte_en,
output wire                     batch_done,
output wire                     out_step,
output wire [31:0]              out_sequence,
output wire [31:0]              out_batch_left,
output wire [31:0]              retired_slots,
output wire [$clog2(WB_DEPTH):0] buffered_slots
);
    localparam integer BYTE_LANES = WORD_BITS / 32'd8;
    localparam [31:0] ENTRY_COUNT = ENTRIES;
    localparam [31:0] COLLECT_TICKS = ENTRIES;
localparam integer WB_INDEX_BITS = $clog2(WB_DEPTH);
localparam [WB_INDEX_BITS:0] WB_CAPACITY = WB_DEPTH;


    // Each entry is one word-sized line. Stores to the same line merge,
    // with the latest accepted value winning independently for each byte.
    reg [ADDR_BITS-1:0] line_addr [0:ENTRIES-1];
    reg [WORD_BITS-1:0] line_data [0:ENTRIES-1];
    reg [BYTE_LANES-1:0] byte_mask [0:ENTRIES-1];

    reg outstanding;
    reg scope_open;
    reg [31:0] countdown;
    reg [31:0] collect_left;
    reg [31:0] sweep_head;
    reg [31:0] sweep_limit;
    reg [31:0] batch_base;

// WB_DEPTH is a power of two. Records include empty sweep positions
// so batch boundaries survive collector reuse and burst writeback.
reg [ADDR_BITS-1:0] wb_addr [0:WB_DEPTH-1];
reg [WORD_BITS-1:0] wb_data [0:WB_DEPTH-1];
reg [BYTE_LANES-1:0] wb_mask [0:WB_DEPTH-1];
reg [31:0] wb_seq [0:WB_DEPTH-1];
reg [31:0] wb_limit [0:WB_DEPTH-1];
reg wb_last [0:WB_DEPTH-1];
reg [WB_INDEX_BITS:0] wb_wr;
reg [WB_INDEX_BITS:0] wb_rd;
reg wb_burst;
reg [31:0] wb_retired;

    // The first accepted store opens a collection window. Collection ends
    // automatically, followed by a complete sweep of the entry array.
// Collection takes ENTRIES enabled ticks; a blocked sweep holds its
// current slot and watchdog until its writeback record can be queued.
    // i_ce explicitly pauses the engine, including its watchdog.
    // The downstream port is always accepting: out_valid is a write strobe.
    // No subsequent input store is needed to flush a batch.

    reg hit_found;
    reg free_found;
    reg [31:0] hit_slot;
    reg [31:0] free_slot;

    always @(*) begin
        hit_found = 1'b0;
        free_found = 1'b0;
        hit_slot = 32'd0;
        free_slot = 32'd0;
        for (integer s = 32'd0; s < ENTRIES; s = s + 32'd1) begin
            if (!hit_found &&
                byte_mask[s] != {BYTE_LANES{1'b0}} &&
                line_addr[s] == in_line_addr) begin
                hit_found = 1'b1;
                hit_slot = s;
            end
            if (!free_found && byte_mask[s] == {BYTE_LANES{1'b0}}) begin
                free_found = 1'b1;
                free_slot = s;
            end
        end
    end

    wire [31:0] write_slot = hit_found ? hit_slot : free_slot;
    wire accepting_phase = !outstanding || collect_left != 32'd0;

    // Empty-byte commands are refused explicitly, rather than accepted
    // and discarded. A full collector can still accept a matching line.
    assign in_ready = rst_n && i_ce && accepting_phase &&
                      (|in_byte_en) && (hit_found || free_found);
    wire take_store = in_valid && in_ready;

    wire [31:0] drain_index = sweep_head - batch_base;
    wire index_ok = drain_index < ENTRY_COUNT;
    wire scanning = outstanding && collect_left == 32'd0;
    wire slot_live = index_ok ?
                    (byte_mask[drain_index] != {BYTE_LANES{1'b0}}) : 1'b0;

wire [WB_INDEX_BITS-1:0] wb_read_slot =
    wb_rd[WB_INDEX_BITS-1:0];
wire [WB_INDEX_BITS-1:0] wb_write_slot =
    wb_wr[WB_INDEX_BITS-1:0];
wire [WB_INDEX_BITS:0] wb_used = wb_wr - wb_rd;
wire wb_empty = wb_wr == wb_rd;
wire wb_full = (wb_write_slot == wb_read_slot) &&
               (wb_wr[WB_INDEX_BITS] != wb_rd[WB_INDEX_BITS]);
wire wb_pop = i_ce && wb_burst && !wb_empty;
wire wb_room = !wb_full || wb_pop;
wire wb_push = i_ce && scanning && wb_room;
wire sweep_last = (sweep_head + 32'd1) == sweep_limit;
wire wb_visible = wb_burst && !wb_empty &&
                  (|wb_mask[wb_read_slot]);

assign out_valid = i_ce && wb_visible;
assign out_line_addr = wb_visible ?
                       wb_addr[wb_read_slot] : {ADDR_BITS{1'b0}};
assign out_data = wb_visible ?
                  wb_data[wb_read_slot] : {WORD_BITS{1'b0}};
assign out_byte_en = wb_visible ?
                     wb_mask[wb_read_slot] : {BYTE_LANES{1'b0}};
assign batch_done = wb_pop && wb_last[wb_read_slot];
assign out_step = wb_pop;
assign out_sequence = !wb_empty ?
                      wb_seq[wb_read_slot] : 32'd0;
assign out_batch_left = !wb_empty ?
    (wb_limit[wb_read_slot] - wb_seq[wb_read_slot]) : 32'd0;
assign retired_slots = wb_retired;
assign buffered_slots = wb_used;

initial begin
    wb_wr = {(WB_INDEX_BITS+1){1'b0}};
    wb_rd = {(WB_INDEX_BITS+1){1'b0}};
    wb_burst = 1'b0;
    wb_retired = 32'd0;
    for (integer q = 32'd0; q < WB_DEPTH; q = q + 32'd1) begin
        wb_addr[q] = {ADDR_BITS{1'b0}};
        wb_data[q] = {WORD_BITS{1'b0}};
        wb_mask[q] = {BYTE_LANES{1'b0}};
        wb_seq[q] = 32'd0;
        wb_limit[q] = 32'd0;
        wb_last[q] = 1'b0;
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        wb_wr <= {(WB_INDEX_BITS+1){1'b0}};
        wb_rd <= {(WB_INDEX_BITS+1){1'b0}};
        wb_burst <= 1'b0;
        wb_retired <= 32'd0;
        for (integer q = 32'd0; q < WB_DEPTH; q = q + 32'd1) begin
            wb_addr[q] <= {ADDR_BITS{1'b0}};
            wb_data[q] <= {WORD_BITS{1'b0}};
            wb_mask[q] <= {BYTE_LANES{1'b0}};
            wb_seq[q] <= 32'd0;
            wb_limit[q] <= 32'd0;
            wb_last[q] <= 1'b0;
        end
    end else if (i_ce) begin
        if (wb_pop) begin
            wb_rd <= wb_rd + 1'b1;
            wb_retired <= wb_retired + 32'd1;
        end
        if (wb_push) begin
            wb_wr <= wb_wr + 1'b1;
            wb_addr[wb_write_slot] <= slot_live ?
                line_addr[drain_index] : {ADDR_BITS{1'b0}};
            wb_data[wb_write_slot] <= slot_live ?
                line_data[drain_index] : {WORD_BITS{1'b0}};
            wb_mask[wb_write_slot] <= slot_live ?
                byte_mask[drain_index] : {BYTE_LANES{1'b0}};
            wb_seq[wb_write_slot] <= sweep_head;
            wb_limit[wb_write_slot] <= sweep_limit;
            wb_last[wb_write_slot] <= sweep_last;
        end
        if (wb_pop && wb_used == 1'b1 && !wb_push)
            wb_burst <= 1'b0;
        if (wb_push &&
            ((wb_used == (WB_CAPACITY - 1'b1)) || sweep_last))
            wb_burst <= 1'b1;
    end
end

    initial begin
        outstanding = 1'b0;
        scope_open = 1'b0;
        countdown = 32'd0;
        collect_left = 32'd0;
        sweep_head = 32'd0;
        sweep_limit = 32'd0;
        batch_base = 32'd0;
        for (integer n = 32'd0; n < ENTRIES; n = n + 32'd1) begin
            line_addr[n] = {ADDR_BITS{1'b0}};
            line_data[n] = {WORD_BITS{1'b0}};
            byte_mask[n] = {BYTE_LANES{1'b0}};
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            outstanding <= 1'b0;
            scope_open <= 1'b0;
            countdown <= 32'd0;
            collect_left <= 32'd0;
            sweep_head <= 32'd0;
            sweep_limit <= 32'd0;
            batch_base <= 32'd0;
            for (integer n = 32'd0; n < ENTRIES; n = n + 32'd1) begin
                line_addr[n] <= {ADDR_BITS{1'b0}};
                line_data[n] <= {WORD_BITS{1'b0}};
                byte_mask[n] <= {BYTE_LANES{1'b0}};
            end
        end else if (i_ce) begin
            if (!outstanding) begin
                if (take_store) begin
                    outstanding <= 1'b1;
                    // Q: the first store of a new batch is accepted.
                    scope_open <= 1'b1;
                    countdown <= COLLECT_TICKS + ENTRY_COUNT;
                    collect_left <= COLLECT_TICKS;
                    batch_base <= sweep_head;
                    sweep_limit <= sweep_head + ENTRY_COUNT;
                end
            end else begin
if (collect_left != 32'd0 || wb_push)
    countdown <= countdown - 32'd1;
                if (collect_left != 32'd0) begin
                    collect_left <= collect_left - 32'd1;
end else if (wb_push) begin
                    if (index_ok)
                        byte_mask[drain_index] <= {BYTE_LANES{1'b0}};
                    sweep_head <= sweep_head + 32'd1;
                    if ((sweep_head + 32'd1) == sweep_limit) begin
                        outstanding <= 1'b0;
                        // R: the final slot has been serviced.
                        scope_open <= 1'b0;
                    end
                end
            end

            if (take_store) begin
                line_addr[write_slot] <= in_line_addr;
                byte_mask[write_slot] <= byte_mask[write_slot] | in_byte_en;
                for (integer b = 32'd0; b < BYTE_LANES; b = b + 32'd1) begin
                    if (in_byte_en[b])
                        line_data[write_slot][b*8 +: 8] <= in_data[b*8 +: 8];
                end
            end
        end
    end

    // Between batch acceptance and batch completion, the watchdog must
    // never expire while that batch remains outstanding.
    always @(posedge clk)
        assert (!scope_open || !outstanding || countdown != 32'd0);

always @(posedge clk)
    assert (!wb_pop || wb_seq[wb_read_slot] == wb_retired);
endmodule