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
    output wire                            o_full,
    output wire [READERS-1:0]              o_empty,
    output wire [READERS*DATA_W-1:0]       o_records
);
    // DEPTH is a power of two, at least two. READERS is at least four.
    // The default configuration has four 64-bit entries and four consumers.
    // Pointers are free-running transaction counters; only their low address
    // bits select storage. Arithmetic on transaction counters is modular.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;

    reg [DATA_W-1:0] storage [0:DEPTH-1];
    reg [COUNT_W-1:0] wptr;
    reg [COUNT_W-1:0] rptr [0:READERS-1];
    reg [COUNT_W-1:0] used [0:READERS-1];
    reg armed;

    wire [READERS-1:0] at_capacity;
    wire [READERS-1:0] consume;
    wire capacity_full;
    wire enqueue;
    wire all_empty;

    initial begin
        wptr = 64'd0;
        armed = 1'b0;
    end

    genvar slot;
    generate
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin : g_storage_init
            initial storage[slot] = 64'd0;
        end
    endgenerate

    assign capacity_full = |at_capacity;
    // Request strobes use full/empty status, without a ready/valid protocol.
    // A disabled cycle refuses writes and leaves every state register alone.
    assign o_full = !i_ce || capacity_full;
    assign enqueue = i_write && !o_full;
    assign consume = {READERS{i_ce}} & i_read & ~o_empty;
    assign all_empty = &o_empty;

    always @(posedge clk) begin
        if (i_ce) begin
            if (enqueue) begin
                storage[wptr[ADDR_W-1:0]] <= i_record;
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

    // After Q, a globally drained multicast stream has balanced aggregate
    // reader progress under either partition of the four checked consumers.
    // These are the only assertions; the structural relations are external.
    always @(posedge clk) begin
        if (armed && all_empty) begin
            assert ((rptr[0] + rptr[1]) == (rptr[2] + rptr[3]));
            assert ((rptr[0] + rptr[2]) == (rptr[1] + rptr[3]));
        end
    end
endmodule