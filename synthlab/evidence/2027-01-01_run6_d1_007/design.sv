module placement_update_multicast #(
    parameter integer DEPTH = 4,
    parameter integer READERS = 4,
    parameter integer DATA_W = 64,
    parameter integer COUNT_W = 64
) (
    input  wire                            clk,
    input  wire                            i_ce,
    input  wire                            i_write,
    input  wire [DATA_W-1:0]               i_record,
    input  wire [READERS-1:0]              i_read,
    input  wire                            i_peer_write, i_peer_read,
    input  wire [DATA_W-1:0]                i_peer_record,
    output wire                            o_full,
    output wire [READERS-1:0]              o_empty,
    output wire                            o_peer_ready, o_peer_empty,
    output wire [DATA_W-1:0]                o_peer_record,
    output wire [READERS*DATA_W-1:0]       o_records
);
    // DEPTH is a power of two, at least two. READERS is at least four.
    // The default configuration has four 64-bit entries and four consumers.
    // Pointers are free-running transaction counters; only their low address
    // bits select storage. Arithmetic on transaction counters is modular.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam integer CHANNELS = 2, PEER_DEPTH = 6;
    localparam integer PEER_AW = $clog2(PEER_DEPTH), PEER_CW = $clog2(PEER_DEPTH+1);
    localparam integer TOTAL_DEPTH = DEPTH + PEER_DEPTH, FREE_W = $clog2(TOTAL_DEPTH+1);

    reg [DATA_W-1:0] storage [0:TOTAL_DEPTH-1];
    reg [COUNT_W-1:0] wptr;
    reg [COUNT_W-1:0] rptr [0:READERS-1];
    reg [COUNT_W-1:0] used [0:READERS-1];
    reg armed;
    reg [PEER_AW-1:0] peer_widx, peer_ridx;
    reg [PEER_CW-1:0] peer_used;
    reg [$clog2(CHANNELS)-1:0] next_lane;
    reg [FREE_W-1:0] shared_free;
    reg [ADDR_W:0] multicast_live, after_read;
    integer scan;

    wire [READERS-1:0] at_capacity;
    wire [READERS-1:0] consume;
    wire capacity_full;
    wire enqueue;
    wire all_empty;
    wire peer_push = i_peer_write && o_peer_ready;
    wire peer_pop = i_ce && i_peer_read && !o_peer_empty;

    initial begin
        wptr = 64'd0;
        armed = 1'b0;
        peer_widx = 0;
        peer_ridx = 0;
        peer_used = 0;
        next_lane = 0;
        shared_free = TOTAL_DEPTH;
    end

    genvar slot;
    generate
        for (slot = 0; slot < TOTAL_DEPTH; slot = slot + 1) begin : g_storage_init
            initial storage[slot] = 64'd0;
        end
    endgenerate

    assign capacity_full = |at_capacity;
    // Request strobes use full/empty status, without a ready/valid protocol.
    // A disabled cycle refuses writes and leaves every state register alone.
    assign o_full = !i_ce || capacity_full || (shared_free == 0) || (i_peer_write && (peer_used < PEER_DEPTH) && next_lane);
    assign enqueue = i_write && !o_full;
    assign consume = {READERS{i_ce}} & i_read & ~o_empty;
    assign all_empty = &o_empty;
    assign o_peer_ready = i_ce && (peer_used < PEER_DEPTH) && (shared_free != 0) && (!i_write || capacity_full || next_lane);
    assign o_peer_empty = (peer_used == 0);
    assign o_peer_record = storage[DEPTH + peer_ridx];
    always @(*) begin
        multicast_live = 0; after_read = 0;
        for (scan = 0; scan < READERS; scan = scan + 1) begin
            if (used[scan] > multicast_live) multicast_live = used[scan];
            if ((used[scan] - consume[scan]) > after_read)
                after_read = used[scan] - consume[scan];
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (enqueue || peer_push) begin
                storage[peer_push ? DEPTH + peer_widx : wptr[ADDR_W-1:0]] <= peer_push ? i_peer_record : i_record;
                next_lane <= enqueue;
            end
            if (peer_push) peer_widx <= (peer_widx == PEER_DEPTH-1) ? 0 : peer_widx + 1'b1;
            if (peer_pop) peer_ridx <= (peer_ridx == PEER_DEPTH-1) ? 0 : peer_ridx + 1'b1;
            peer_used <= peer_used + peer_push - peer_pop;
            shared_free <= shared_free + multicast_live - after_read + peer_pop - enqueue - peer_push;
            if (enqueue) begin
                wptr <= wptr + 64'd1;
                // Q is the first accepted placement-update record.
                // This scope latch is never cleared.
                armed <= 1'b1;
            end
        end
    end

    genvar reader;
    generate
        for (reader = 0; reader < READERS; reader = reader + 1) begin : g_reader
            initial begin
                rptr[reader] = 64'd0;
                used[reader] = 64'd0;
            end

            assign o_empty[reader] = (used[reader] == 64'd0);
            assign at_capacity[reader] = (used[reader] == CAPACITY);

            // A nonempty head is visible without a read request. Each reader
            // advances independently; a slot is reused only after all readers
            // have passed it. Output data is meaningful while not empty.
            assign o_records[reader*DATA_W +: DATA_W] =
                storage[rptr[reader][ADDR_W-1:0]];

            always @(posedge clk) begin
                if (i_ce) begin
                    if (consume[reader])
                        rptr[reader] <= rptr[reader] + 64'd1;

                    case ({enqueue, consume[reader]})
                        2'b10: used[reader] <= used[reader] + 64'd1;
                        2'b01: used[reader] <= used[reader] - 64'd1;
                        default: used[reader] <= used[reader];
                    endcase
                end
            end
        end
    endgenerate
    always @(posedge clk) begin
        if (all_empty && o_peer_empty) begin
            assert (shared_free == TOTAL_DEPTH);
        end
    end

    // After Q, a globally drained multicast stream has balanced aggregate
    // reader progress under either partition of the four checked consumers.
    // The multicast structural relations are external.
    always @(posedge clk) begin
        if (armed && all_empty) begin
            assert ((rptr[0] + rptr[1]) == (rptr[2] + rptr[3]));
            assert ((rptr[0] + rptr[2]) == (rptr[1] + rptr[3]));
        end
    end
endmodule