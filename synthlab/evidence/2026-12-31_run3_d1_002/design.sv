module scoped_burst_formatter #(
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer PACKET_BEATS = 6,
parameter integer HEADER_BEATS = 3,
parameter integer PEER_DEPTH = 4,
parameter integer WORK_W = $clog2((PEER_DEPTH + 1) * PACKET_BEATS + 1)
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [DATA_W-1:0]    in_data,
    output wire                 out_valid,
    input  wire                 out_ready,
    output wire [DATA_W-1:0]    out_data,
    output wire [COUNT_W-1:0]   out_index,
output wire                 out_last,
input  wire                 peer_in_valid,
output wire                 peer_in_ready,
input  wire [DATA_W-1:0]     peer_in_data,
output wire                 out_lane,
output reg  [WORK_W-1:0]     pending_beats
);
    // Supported configuration: 2 <= HEADER_BEATS < PACKET_BEATS <= 16.
    // One accepted seed byte produces PACKET_BEATS consecutive byte values.
    // The first HEADER_BEATS transfers form the packet header.
    // Countdown cycles are output-service cycles: backpressure pauses them.
    localparam [COUNT_W-1:0] C_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] C_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] N_BEATS = PACKET_BEATS;
    localparam [COUNT_W-1:0] N_HEADER = HEADER_BEATS;
    localparam [COUNT_W-1:0] ST_IDLE = C_ZERO;
    localparam [COUNT_W-1:0] ST_FIRST = C_ONE;
    localparam [COUNT_W-1:0] ST_LAST = N_BEATS;
    localparam [DATA_W-1:0] DATA_ZERO = {DATA_W{1'b0}};
    localparam [DATA_W-1:0] DATA_ONE = {{(DATA_W-1){1'b0}}, 1'b1};

    // Binary FSM: encoding 0 is idle; encodings 1..PACKET_BEATS
    // select successive output modes. All higher encodings are unreachable.
    reg [COUNT_W-1:0] state;
    reg [COUNT_W-1:0] beat_index;
    reg [COUNT_W-1:0] packet_left;
    reg [COUNT_W-1:0] header_left;
    reg [DATA_W-1:0] payload;
    reg armed;
localparam integer CHANNELS = 2;
reg [DATA_W-1:0] peer_data [0:PEER_DEPTH-1];
reg [$clog2(PACKET_BEATS+1)-1:0] peer_left [0:PEER_DEPTH-1];
reg [$clog2(PEER_DEPTH)-1:0] peer_rd, peer_wr;
reg [$clog2(PEER_DEPTH+1)-1:0] peer_count;
reg [$clog2(CHANNELS)-1:0] next_lane, held_lane;
reg grant_held;
integer qi;
wire peer_pending, select_peer, peer_push, peer_fire, peer_pop;

    wire packet_pending;
    wire header_pending;
    assign packet_pending = (state != ST_IDLE);
    assign header_pending = packet_pending && (state <= N_HEADER);
    assign in_ready = (state == ST_IDLE);
assign peer_pending = (peer_count != 0);
assign select_peer = grant_held ? held_lane : (peer_pending && (!packet_pending || next_lane));
assign peer_in_ready = (peer_count < PEER_DEPTH);
assign peer_push = peer_in_valid && peer_in_ready;
assign peer_fire = out_valid && out_ready && select_peer;
assign peer_pop = peer_fire && (peer_left[peer_rd] == C_ONE);
assign out_lane = select_peer;
assign out_valid = select_peer ? peer_pending : packet_pending;
assign out_data = select_peer ? (peer_data[peer_rd] + (N_BEATS - peer_left[peer_rd])) : payload;
assign out_index = select_peer ? (N_BEATS - peer_left[peer_rd]) : beat_index;
assign out_last = out_valid && (select_peer ? (peer_left[peer_rd] == C_ONE) : (state == ST_LAST));

    initial begin
        state = ST_IDLE;
        beat_index = C_ZERO;
        packet_left = C_ZERO;
        header_left = C_ZERO;
        payload = DATA_ZERO;
        armed = 1'b0;
peer_rd = 0; peer_wr = 0; peer_count = 0; pending_beats = 0;
next_lane = 0; held_lane = 0; grant_held = 1'b0;
for (qi = 0; qi < PEER_DEPTH; qi = qi + 1) begin
    peer_data[qi] = DATA_ZERO; peer_left[qi] = C_ZERO;
end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_IDLE;
            beat_index <= C_ZERO;
            packet_left <= C_ZERO;
            header_left <= C_ZERO;
            payload <= DATA_ZERO;
            armed <= 1'b0;
peer_rd <= 0; peer_wr <= 0; peer_count <= 0; pending_beats <= 0;
next_lane <= 0; held_lane <= 0; grant_held <= 1'b0;
for (qi = 0; qi < PEER_DEPTH; qi = qi + 1) begin
    peer_data[qi] <= DATA_ZERO; peer_left[qi] <= C_ZERO;
end
        end else begin
pending_beats <= pending_beats + ((in_valid && in_ready) ? PACKET_BEATS : 0)
                 + (peer_push ? PACKET_BEATS : 0) - ((out_valid && out_ready) ? 1 : 0);
grant_held <= out_valid && !out_ready;
if (!grant_held) held_lane <= select_peer;
if (out_valid && out_ready) next_lane <= !select_peer;
peer_count <= peer_count + peer_push - peer_pop;
if (peer_push) begin
    peer_data[peer_wr] <= peer_in_data; peer_left[peer_wr] <= N_BEATS;
    peer_wr <= (peer_wr == PEER_DEPTH-1) ? 0 : peer_wr + 1'b1;
end
if (peer_fire) begin
    peer_left[peer_rd] <= peer_left[peer_rd] - C_ONE;
    if (peer_pop) peer_rd <= (peer_rd == PEER_DEPTH-1) ? 0 : peer_rd + 1'b1;
end
            if (in_valid && in_ready) begin
                state <= ST_FIRST;
                beat_index <= C_ZERO;
                packet_left <= N_BEATS;
                header_left <= N_HEADER;
                payload <= in_data;
                // Q is acceptance of the first seed after reset.
                armed <= 1'b1;
end else if (out_valid && out_ready && !select_peer) begin
                payload <= payload + DATA_ONE;
                if (state == ST_LAST) begin
                    state <= ST_IDLE;
                    beat_index <= C_ZERO;
                    packet_left <= C_ZERO;
                    header_left <= C_ZERO;
                end else begin
                    state <= state + C_ONE;
                    beat_index <= beat_index + C_ONE;
                    packet_left <= packet_left - C_ONE;
                    if (header_pending)
                        header_left <= header_left - C_ONE;
                end
            end
        end
    end

    // Both deadlines stop during receiver backpressure. Output valid does
    // not depend on ready, and output data remains stable while stalled.
    always @(posedge clk) begin
        if (armed && packet_pending)
            assert (packet_left != C_ZERO);
        if (armed && header_pending)
            assert (header_left != C_ZERO);
    end
always @(posedge clk) begin
    if (out_valid && out_ready)
        assert (pending_beats != 0);
end
endmodule