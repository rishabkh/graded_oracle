module cluster_image_copy_file #(
    parameter integer WORD_W = 8,
    parameter integer ENTRIES = 48,
    parameter integer CLUSTERS = 4
) (
    input  wire                  clk,
    input  wire                  i_ce,

    input  wire                  i_cfg_valid,
    input  wire [WORD_W-1:0]     i_cfg_base,
    output wire                  o_cfg_ready,
    output wire [WORD_W-1:0]     o_image_base,

    input  wire                  i_window_valid,
    input  wire                  i_window_value,
    output wire                  o_window_ready,
    output wire                  o_window_active,

    input  wire                  i_program_valid,
    input  wire [WORD_W-1:0]     i_program_cluster,
    input  wire [WORD_W-1:0]     i_program_addr,
    input  wire [WORD_W-1:0]     i_program_data,
    output wire                  o_program_ready,
    output wire [WORD_W-1:0]     o_program_rdata,

    input  wire                  i_copy_valid,
    input  wire [WORD_W-1:0]     i_copy_src_cluster,
    input  wire [WORD_W-1:0]     i_copy_src_addr,
    input  wire [WORD_W-1:0]     i_copy_dst_cluster,
    input  wire [WORD_W-1:0]     i_copy_dst_addr,
    output wire                  o_copy_ready,

    output wire                  o_result_valid,
    input  wire                  i_result_ready,
    output wire [WORD_W-1:0]     o_result_data,
    output wire [WORD_W-1:0]     o_result_dst_cluster,
    output wire [WORD_W-1:0]     o_result_dst_addr,
    output wire [WORD_W-1:0]     o_result_ticket,
    output wire [WORD_W-1:0]     o_pending
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] CAPACITY = ENTRIES;
    localparam [WORD_W-1:0] LAST_ENTRY = ENTRIES - 32'd1;
    localparam [WORD_W-1:0] CLUSTER_COUNT = CLUSTERS;

    // ENTRIES local image words per cluster, flattened only for indexing.
    reg [WORD_W-1:0] cluster_rf [0:CLUSTERS*ENTRIES-1];

    // A shared, single-port inter-cluster copy queue.
    reg [WORD_W-1:0] queue_data        [0:ENTRIES-1];
    reg [WORD_W-1:0] queue_dst_cluster [0:ENTRIES-1];
    reg [WORD_W-1:0] queue_dst_addr    [0:ENTRIES-1];
    reg [WORD_W-1:0] queue_ticket      [0:ENTRIES-1];
    reg [WORD_W-1:0] q_wptr;
    reg [WORD_W-1:0] q_rptr;

    // Each endpoint retains binary accounting and a registered Gray ticket.
    // Tickets carry a configurable image-generation starting value.
    reg [WORD_W-1:0] image_base;
    reg [WORD_W-1:0] issued_seq;
    reg [WORD_W-1:0] retired_seq;
    reg [WORD_W-1:0] tail_gray;
    reg [WORD_W-1:0] head_gray;
    reg [WORD_W-1:0] pending_count;
    reg window_active;

    function [WORD_W-1:0] gray_to_binary;
        input [WORD_W-1:0] value;
        integer b;
        begin
            gray_to_binary[WORD_W-1] = value[WORD_W-1];
            for (b = WORD_W-2; b >= 0; b = b-1)
                gray_to_binary[b] = gray_to_binary[b+1] ^ value[b];
        end
    endfunction

    wire [WORD_W-1:0] tail_ticket = issued_seq + image_base;
    wire [WORD_W-1:0] head_ticket = retired_seq + image_base;
    wire [WORD_W-1:0] next_tail_ticket = tail_ticket + ONE;
    wire [WORD_W-1:0] next_head_ticket = head_ticket + ONE;
    wire [WORD_W-1:0] observed_tail = gray_to_binary(tail_gray);
    wire [WORD_W-1:0] observed_head = gray_to_binary(head_gray);
    wire [WORD_W-1:0] full_ticket = observed_head + CAPACITY;
    wire queue_full = (observed_tail == full_ticket);
    wire queue_empty = (tail_gray == head_gray);

    wire copy_address_ok =
        (i_copy_src_cluster < CLUSTER_COUNT) &&
        (i_copy_dst_cluster < CLUSTER_COUNT) &&
        (i_copy_src_cluster != i_copy_dst_cluster) &&
        (i_copy_src_addr < CAPACITY) &&
        (i_copy_dst_addr < CAPACITY);
    wire program_address_ok =
        (i_program_cluster < CLUSTER_COUNT) &&
        (i_program_addr < CAPACITY);

    // Configuration changes only at an empty-queue boundary. A waiting
    // configuration command blocks new copies, but never blocks draining.
    assign o_cfg_ready = i_ce && queue_empty;
    assign o_copy_ready = i_ce && !i_cfg_valid && !queue_full && copy_address_ok;
    assign o_result_valid = i_ce && !queue_empty;
    wire configure = i_cfg_valid && o_cfg_ready;
    wire enqueue = i_copy_valid && o_copy_ready;
    wire retire = o_result_valid && i_result_ready;

    // Q is an accepted command carrying value one; R carries value zero.
    // Opening waits for an empty boundary; closing is always available.
    assign o_window_ready = i_ce && (!i_window_value || queue_empty);
    wire window_command = i_window_valid && o_window_ready;

    // Local writes commit on their acceptance edge. Copy commits have
    // priority, with explicit backpressure rather than a lost local write.
    assign o_program_ready = i_ce && !retire && program_address_ok;
    wire program_write = i_program_valid && o_program_ready;
    assign o_program_rdata = program_address_ok ?
        cluster_rf[i_program_cluster * ENTRIES + i_program_addr] : ZERO;

    assign o_result_data = queue_data[q_rptr];
    assign o_result_dst_cluster = queue_dst_cluster[q_rptr];
    assign o_result_dst_addr = queue_dst_addr[q_rptr];
    assign o_result_ticket = queue_ticket[q_rptr];
    assign o_pending = pending_count;
    assign o_image_base = image_base;
    assign o_window_active = window_active;

    integer n;
    initial begin
        image_base = ZERO;
        issued_seq = ZERO;
        retired_seq = ZERO;
        tail_gray = ZERO;
        head_gray = ZERO;
        pending_count = ZERO;
        q_wptr = ZERO;
        q_rptr = ZERO;
        window_active = 1'b0;
        for (n = 0; n < CLUSTERS*ENTRIES; n = n+1)
            cluster_rf[n] = ZERO;
        for (n = 0; n < ENTRIES; n = n+1) begin
            queue_data[n] = ZERO;
            queue_dst_cluster[n] = ZERO;
            queue_dst_addr[n] = ZERO;
            queue_ticket[n] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (window_command)
                window_active <= i_window_value;

            if (configure) begin
                image_base <= i_cfg_base;
                issued_seq <= ZERO;
                retired_seq <= ZERO;
                tail_gray <= i_cfg_base ^ (i_cfg_base >> 8'd1);
                head_gray <= i_cfg_base ^ (i_cfg_base >> 8'd1);
                pending_count <= ZERO;
                q_wptr <= ZERO;
                q_rptr <= ZERO;
            end else begin
                if (enqueue) begin
                    // Snapshot the source at acceptance. A simultaneous
                    // local write has ordinary read-before-write semantics.
                    queue_data[q_wptr] <=
                        cluster_rf[i_copy_src_cluster * ENTRIES + i_copy_src_addr];
                    queue_dst_cluster[q_wptr] <= i_copy_dst_cluster;
                    queue_dst_addr[q_wptr] <= i_copy_dst_addr;
                    queue_ticket[q_wptr] <= tail_ticket;
                    issued_seq <= issued_seq + ONE;
                    tail_gray <= next_tail_ticket ^ (next_tail_ticket >> 8'd1);
                    q_wptr <= (q_wptr == LAST_ENTRY) ? ZERO : q_wptr + ONE;
                end

                if (retire) begin
                    cluster_rf[queue_dst_cluster[q_rptr] * ENTRIES +
                               queue_dst_addr[q_rptr]] <= queue_data[q_rptr];
                    retired_seq <= retired_seq + ONE;
                    head_gray <= next_head_ticket ^ (next_head_ticket >> 8'd1);
                    q_rptr <= (q_rptr == LAST_ENTRY) ? ZERO : q_rptr + ONE;
                end

                case ({enqueue, retire})
                    2'b10: pending_count <= pending_count + ONE;
                    2'b01: pending_count <= pending_count - ONE;
                    default: pending_count <= pending_count;
                endcase
            end

            if (program_write)
                cluster_rf[i_program_cluster * ENTRIES + i_program_addr] <=
                    i_program_data;
        end
    end

    assert property (!window_active || (pending_count <= CAPACITY));
endmodule