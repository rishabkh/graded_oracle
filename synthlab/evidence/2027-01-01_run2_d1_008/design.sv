module pixel_flit_router #(
    parameter integer PORTS = 4,
    parameter integer DATA_W = 64,
    parameter [63:0] BUFFER_DEPTH = 64'd256
) (
    input  wire                         clk,
    input  wire                         rst,
    input  wire                         i_ce,
    input  wire                         begin_image,
    input  wire                         end_image,
    input  wire [PORTS-1:0]             in_present,
    input  wire [PORTS*DATA_W-1:0]      in_data,
    input  wire                         in_rotate,
    output reg  [PORTS-1:0]             out_present,
output reg  [PORTS*DATA_W-1:0]      out_data,
input  wire                         peer_in_present,
input  wire [DATA_W-1:0]            peer_in_data,
output wire                         in_ready, peer_in_ready,
output reg                          peer_out_present,
output reg  [63:0]                  peer_receipts, peer_issued, bus_retired
);

// Pixel-flit bundles are accepted together when in_ready is high.
// Routing is straight through or a cyclic one-port rotation.
// Main bundles and queued peer words alternate on the shared egress.
// peer_out_present qualifies out_data[0 +: DATA_W], not out_present.
    // Inputs and outputs are sampled only on enabled rising edges.
    // Supported parameters: 1 <= PORTS <= 16 and BUFFER_DEPTH >= 1.

    // Each ingress has 256 rotating buffer entries by default. There is
// one live main bundle in these banks; an egress stall retains its
// bank and backpressures main ingress without stalling image controls.
    reg [DATA_W-1:0] input_buffer [0:PORTS-1][0:BUFFER_DEPTH-64'd1];
    reg route_field [0:BUFFER_DEPTH-64'd1];
    reg [63:0] write_slot;
    reg [63:0] read_slot;
    reg [PORTS-1:0] queued_mask;

    reg [DATA_W-1:0] switch_data [0:PORTS-1];
    reg [PORTS-1:0] switch_mask;
    reg switch_config;

    // Shadow history counts bundles, including partially populated ones.
    // All four totals use modulo-2^64 arithmetic.
    reg [63:0] receipt_shadow;
    reg [63:0] dequeued_total;
    reg [63:0] switched_total;
    reg [63:0] retired_total;
    reg window;
localparam integer CHANNELS = 2, PEER_DEPTH = 7;
localparam integer PEER_PTR_W = $clog2(PEER_DEPTH), PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
reg [DATA_W-1:0] peer_data [0:PEER_DEPTH-1];
reg [PEER_PTR_W-1:0] peer_head, peer_tail;
reg [PEER_COUNT_W-1:0] peer_count;
reg [$clog2(CHANNELS)-1:0] bus_turn;
wire grant_peer = (peer_count != 0) && (!(|switch_mask) || bus_turn);
wire grant_main = (|switch_mask) && !grant_peer;
wire switch_ready = !(|switch_mask) || grant_main;
wire queue_ready = !(|queued_mask) || switch_ready;
assign in_ready = i_ce && !rst && queue_ready;
assign peer_in_ready = i_ce && !rst && ((peer_count < PEER_DEPTH) || grant_peer);
wire peer_push = peer_in_present && peer_in_ready;

    initial begin
        write_slot = 64'd0;
        read_slot = 64'd0;
        queued_mask = {PORTS{1'b0}};
        switch_mask = {PORTS{1'b0}};
        switch_config = 1'b0;
        out_present = {PORTS{1'b0}};
        out_data = {PORTS*DATA_W{1'b0}};
        receipt_shadow = 64'd0;
        dequeued_total = 64'd0;
        switched_total = 64'd0;
        retired_total = 64'd0;
        window = 1'b0;
peer_head = 0; peer_tail = 0; peer_count = 0; bus_turn = 1'b0;
peer_out_present = 1'b0;
peer_receipts = 64'd0; peer_issued = 64'd0; bus_retired = 64'd0;
for (integer q = 0; q < PEER_DEPTH; q = q + 1)
    peer_data[q] = {DATA_W{1'b0}};
        for (integer p = 0; p < PORTS; p = p + 1) begin
            switch_data[p] = {DATA_W{1'b0}};
            for (integer s = 0; s < BUFFER_DEPTH; s = s + 1)
                input_buffer[p][s] = {DATA_W{1'b0}};
        end
        for (integer s = 0; s < BUFFER_DEPTH; s = s + 1)
            route_field[s] = 1'b0;
    end

    always @(posedge clk) begin
        // Even synchronous reset is qualified by i_ce: low means a
        // complete architectural stall, including all buffer writes.
        if (i_ce) begin
            if (rst) begin
                write_slot <= 64'd0;
                read_slot <= 64'd0;
                queued_mask <= {PORTS{1'b0}};
                switch_mask <= {PORTS{1'b0}};
                switch_config <= 1'b0;
                out_present <= {PORTS{1'b0}};
                out_data <= {PORTS*DATA_W{1'b0}};
                receipt_shadow <= 64'd0;
                dequeued_total <= 64'd0;
                switched_total <= 64'd0;
                retired_total <= 64'd0;
                window <= 1'b0;
peer_head <= 0; peer_tail <= 0; peer_count <= 0; bus_turn <= 1'b0;
peer_out_present <= 1'b0;
peer_receipts <= 64'd0; peer_issued <= 64'd0; bus_retired <= 64'd0;
for (integer q = 0; q < PEER_DEPTH; q = q + 1)
    peer_data[q] <= {DATA_W{1'b0}};
                for (integer p = 0; p < PORTS; p = p + 1)
                    switch_data[p] <= {DATA_W{1'b0}};
            end else begin
                if (end_image)
                    window <= 1'b0;
                else if (begin_image)
                    window <= 1'b1;
peer_receipts <= peer_receipts + (peer_push ? 64'd1 : 64'd0);
peer_issued <= peer_issued + (grant_peer ? 64'd1 : 64'd0);
bus_retired <= bus_retired + (((|out_present) || peer_out_present) ? 64'd1 : 64'd0);
peer_out_present <= grant_peer;
if (grant_main || grant_peer) bus_turn <= !grant_peer;
case ({peer_push, grant_peer})
    2'b10: peer_count <= peer_count + 1'b1;
    2'b01: peer_count <= peer_count - 1'b1;
endcase
if (peer_push) begin
    peer_data[peer_tail] <= peer_in_data;
    peer_tail <= (peer_tail == PEER_DEPTH - 1) ? 0 : peer_tail + 1'b1;
end
if (grant_peer) peer_head <= (peer_head == PEER_DEPTH - 1) ? 0 : peer_head + 1'b1;

                receipt_shadow <= receipt_shadow
+ ((in_ready && (|in_present)) ? 64'd1 : 64'd0);
                dequeued_total <= dequeued_total
+ ((switch_ready && (|queued_mask)) ? 64'd1 : 64'd0);
                switched_total <= switched_total
+ (grant_main ? 64'd1 : 64'd0);
                retired_total <= retired_total
                    + ((|out_present) ? 64'd1 : 64'd0);

                // Accept every presented ingress lane into its own bank.
if (queue_ready) begin
                queued_mask <= in_present;
                route_field[write_slot] <= in_rotate;
                read_slot <= write_slot;
                if (write_slot == BUFFER_DEPTH - 64'd1)
                    write_slot <= 64'd0;
                else
                    write_slot <= write_slot + 64'd1;
    for (integer p = 0; p < PORTS; p = p + 1) begin
        input_buffer[p][write_slot] <= in_data[p*DATA_W +: DATA_W];
    end
end

                // Advance the previous bundle regardless of new traffic.
if (switch_ready) begin
                switch_mask <= queued_mask;
                switch_config <= route_field[read_slot];
                for (integer p = 0; p < PORTS; p = p + 1) begin
                    switch_data[p] <= input_buffer[p][read_slot];
                end
end

                // Registered, conflict-free permutation switch.
                for (integer p = 0; p < PORTS; p = p + 1) begin
                    if (switch_config) begin
                        out_present[p]
<= grant_main && switch_mask[(p + PORTS - 1) % PORTS];
                        out_data[p*DATA_W +: DATA_W]
                            <= switch_data[(p + PORTS - 1) % PORTS];
                    end else begin
out_present[p] <= grant_main && switch_mask[p];
                        out_data[p*DATA_W +: DATA_W] <= switch_data[p];
                    end
                end
if (grant_peer) out_data[0 +: DATA_W] <= peer_data[peer_head];
            end
        end
    end

    // After begin_image until end_image, an observed egress bundle must
    // have an earlier, not-yet-retired ingress receipt in the shadow.
    // The three conservation relations make their modular difference
    // equal to the number of live bundles, which is between one and three.
    always @(posedge clk)
        if (window && (|out_present))
            assert (receipt_shadow != retired_total);

always @(posedge clk)
    if ((|out_present) || peer_out_present)
        assert ((receipt_shadow + peer_receipts) != bus_retired);

endmodule
