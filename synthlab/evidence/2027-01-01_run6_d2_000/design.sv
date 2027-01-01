module unified_prf_deadline #(
    parameter integer ENTRIES = 64,
    parameter integer TAG_W = $clog2(ENTRIES),
parameter integer PEER_DEPTH = 7,
parameter integer REPAIR_DEPTH = 6
) (
    input  wire                 clk,
    input  wire                 ce,

    input  wire                 req_valid,
    output wire                 req_ready,
    input  wire [TAG_W-1:0]     req_tag,
    input  wire [15:0]          req_data,
    input  wire [15:0]          req_limit,
    input  wire                 req_retire,
    input  wire                 peer_valid,
    output wire                 peer_ready,
    input  wire [TAG_W-1:0]      peer_tag,
    input  wire [15:0]           peer_data,
input  wire                 repair_valid,
output wire                 repair_ready,
input  wire [TAG_W-1:0]      repair_tag,
input  wire [15:0]           repair_data,
output wire                 repair_done,
output wire [TAG_W-1:0]      repair_done_tag,
output wire [15:0]           repair_done_data,

    output wire                 ack_valid,
    output wire [TAG_W-1:0]     ack_tag,
    output wire [15:0]          ack_data,
    output wire                 ack_retire,
    output wire                 ack_lane,

    input  wire [TAG_W-1:0]     src0_tag,
    output wire [15:0]          src0_data,
    output wire                 src0_ready,
    output wire                 src0_committed,
    input  wire [TAG_W-1:0]     src1_tag,
    output wire [15:0]          src1_data,
    output wire                 src1_ready,
    output wire                 src1_committed
);
    localparam integer CHANNELS = 2;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
    localparam integer INFLIGHT_W = $clog2(PEER_DEPTH + 2);
localparam integer WRITE_CHANNELS = 2;
localparam integer REPAIR_PTR_W = $clog2(REPAIR_DEPTH);
localparam integer REPAIR_COUNT_W = $clog2(REPAIR_DEPTH + 1);

    // Power-of-two physical register count. Explicit destination reuse is a
    // new write command, not an additional queued request for the old value.
    reg [15:0] phys_value [0:ENTRIES-1];
    reg [ENTRIES-1:0] ready_bits;
    reg [ENTRIES-1:0] committed_bits;

    // Completion scoreboard and the independently carried producer tag.
    reg outstanding;
    reg [TAG_W-1:0] dest_tag;
    reg [TAG_W-1:0] producer_tag;
    reg [15:0] producer_value;
    reg retire_on_ack;

    // The command directly loads completion_limit. The producer walks toward
    // that modular cursor position while the watchdog counts down separately.
    // A zero limit means one enabled service cycle, starting at cursor FFFF.
    reg [15:0] completion_limit;
    reg [15:0] producer_cursor;
    reg [15:0] countdown;

    // Scope ends permanently at the first retiring acknowledgement.
    reg before_first_retire;
    reg [TAG_W-1:0] peer_q_tag [0:PEER_DEPTH-1];
    reg [15:0] peer_q_data [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_head, peer_tail;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [INFLIGHT_W-1:0] inflight;
    reg [$clog2(CHANNELS)-1:0] turn;

// Nonallocating repair writes share the producer's physical write port.
reg [TAG_W-1:0] repair_q_tag [0:REPAIR_DEPTH-1];
reg [15:0] repair_q_data [0:REPAIR_DEPTH-1];
reg [REPAIR_PTR_W-1:0] repair_head, repair_tail;
reg [REPAIR_COUNT_W-1:0] repair_count;
reg [REPAIR_DEPTH-1:0] repair_blocked;
reg [$clog2(WRITE_CHANNELS)-1:0] write_turn;
wire take_repair, repair_grant, main_port_request;

    wire take_req, take_peer, peer_grant;
assign req_ready = ce && !outstanding && !peer_grant && !repair_grant;
    assign take_req = req_valid && req_ready;
    assign peer_grant = (peer_count != 0) &&
                        ((turn != 0) || !(outstanding || req_valid));
    assign peer_ready = ce && (inflight < PEER_DEPTH);
    assign take_peer = peer_valid && peer_ready;

assign main_port_request = !peer_grant && (outstanding || req_valid);
assign repair_grant = (repair_count != 0) && !repair_blocked[repair_head] &&
                      ((write_turn != 0) || !main_port_request);
assign repair_ready = ce && (repair_count < REPAIR_DEPTH);
assign take_repair = repair_valid && repair_ready;
assign repair_done = ce && repair_grant;
assign repair_done_tag = repair_q_tag[repair_head];
assign repair_done_data = repair_q_data[repair_head];

    // The completion observation port has an always-ready sink. Each accepted
    // command produces one acknowledgement; no further request is required.
assign ack_valid = ce && (peer_grant ||
                   (!repair_grant && outstanding && ready_bits[dest_tag]));
    assign ack_tag = peer_grant ? peer_q_tag[peer_head] : dest_tag;
    assign ack_data = peer_grant ? peer_q_data[peer_head] : phys_value[dest_tag];
    assign ack_retire = !peer_grant && retire_on_ack;
    assign ack_lane = peer_grant;

    // Two independent operand-read/wakeup ports share the unified value array.
    assign src0_data = phys_value[src0_tag];
    assign src0_ready = ready_bits[src0_tag];
    assign src0_committed = ready_bits[src0_tag] && committed_bits[src0_tag];
    assign src1_data = phys_value[src1_tag];
    assign src1_ready = ready_bits[src1_tag];
    assign src1_committed = ready_bits[src1_tag] && committed_bits[src1_tag];

    integer init_idx;
integer repair_idx;
    initial begin
        ready_bits = {ENTRIES{1'b0}};
        committed_bits = {ENTRIES{1'b0}};
        outstanding = 1'b0;
        dest_tag = {TAG_W{1'b0}};
        producer_tag = {TAG_W{1'b0}};
        producer_value = 16'd0;
        retire_on_ack = 1'b0;
        completion_limit = 16'd0;
        producer_cursor = 16'd0;
        countdown = 16'd0;
        before_first_retire = 1'b1;
        peer_head = {PEER_PTR_W{1'b0}};
        peer_tail = {PEER_PTR_W{1'b0}};
        peer_count = {PEER_COUNT_W{1'b0}};
        inflight = {INFLIGHT_W{1'b0}};
        turn = 1'b0;
repair_head = {REPAIR_PTR_W{1'b0}};
repair_tail = {REPAIR_PTR_W{1'b0}};
repair_count = {REPAIR_COUNT_W{1'b0}};
repair_blocked = {REPAIR_DEPTH{1'b0}};
write_turn = 1'b0;
        for (init_idx = 0; init_idx < ENTRIES; init_idx = init_idx + 1)
            phys_value[init_idx] = 16'd0;
        for (init_idx = 0; init_idx < PEER_DEPTH; init_idx = init_idx + 1) begin
            peer_q_tag[init_idx] = {TAG_W{1'b0}};
            peer_q_data[init_idx] = 16'd0;
        end
for (repair_idx = 0; repair_idx < REPAIR_DEPTH; repair_idx = repair_idx + 1) begin
    repair_q_tag[repair_idx] = {TAG_W{1'b0}};
    repair_q_data[repair_idx] = 16'd0;
end
    end

    // ce is the global service clock enable: low freezes every state element.
    // Latency and the watchdog bound are measured in enabled service cycles.
    always @(posedge clk) begin
        if (ce) begin
            inflight <= inflight + take_req + take_peer - ack_valid;
            peer_count <= peer_count + take_peer - peer_grant;
            if (peer_grant || outstanding || take_req) turn <= !peer_grant;
            if (take_peer) begin
                peer_q_tag[peer_tail] <= peer_tag;
                peer_q_data[peer_tail] <= peer_data;
                peer_tail <= (peer_tail == PEER_DEPTH-1) ? 0 : peer_tail + 1'b1;
            end
            if (peer_grant)
                peer_head <= (peer_head == PEER_DEPTH-1) ? 0 : peer_head + 1'b1;
        end
    end

always @(posedge clk) begin
    if (ce) begin
        repair_count <= repair_count + take_repair - repair_grant;
        if (repair_grant || main_port_request)
            write_turn <= !repair_grant;
        if (repair_grant)
            repair_head <= (repair_head == REPAIR_DEPTH-1) ? 0 : repair_head + 1'b1;
        // Decode producer dependencies at launch, outside head arbitration.
        for (repair_idx = 0; repair_idx < REPAIR_DEPTH; repair_idx = repair_idx + 1) begin
            if (take_req)
                repair_blocked[repair_idx] <= (repair_q_tag[repair_idx] == req_tag);
            else if (ack_valid && !peer_grant)
                repair_blocked[repair_idx] <= 1'b0;
        end
        if (take_repair) begin
            repair_q_tag[repair_tail] <= repair_tag;
            repair_q_data[repair_tail] <= repair_data;
            repair_tail <= (repair_tail == REPAIR_DEPTH-1) ? 0 : repair_tail + 1'b1;
            repair_blocked[repair_tail] <= take_req ?
                (repair_tag == req_tag) :
                (outstanding && !(ack_valid && !peer_grant) &&
                 (repair_tag == dest_tag));
        end
    end
end

    always @(posedge clk) begin
if (ce && repair_grant) begin
    phys_value[repair_q_tag[repair_head]] <= repair_q_data[repair_head];
end else if (ce && !peer_grant) begin
            if (outstanding) begin
                countdown <= countdown - 16'd1;
                producer_cursor <= producer_cursor + 16'd1;

                // Wakeup observes the destination's physical ready bit.
                if (ready_bits[dest_tag]) begin
                    outstanding <= 1'b0;
                    if (retire_on_ack) begin
                        committed_bits[dest_tag] <= 1'b1;
                        before_first_retire <= 1'b0;
                    end
                end else if ((producer_cursor + 16'd2) == completion_limit) begin
                    // Write the result one service cycle before its deadline.
                    phys_value[producer_tag] <= producer_value;
                    ready_bits[producer_tag] <= 1'b1;
                end
            end else if (take_req) begin
                outstanding <= 1'b1;
                dest_tag <= req_tag;
                producer_tag <= req_tag;
                producer_value <= req_data;
                retire_on_ack <= req_retire;
                completion_limit <= req_limit;
                committed_bits[req_tag] <= 1'b0;

                if (req_limit == 16'd0) begin
                    producer_cursor <= 16'hffff;
                    countdown <= 16'd1;
                end else begin
                    producer_cursor <= 16'd0;
                    countdown <= req_limit;
                end

                // Minimum-latency commands write at launch. Other commands
                // reserve an unready physical destination until writeback.
                if (req_limit <= 16'd1) begin
                    phys_value[req_tag] <= req_data;
                    ready_bits[req_tag] <= 1'b1;
                end else begin
                    ready_bits[req_tag] <= 1'b0;
                end
            end
        end
    end

    always @(posedge clk)
        assert (!before_first_retire || !outstanding || (countdown != 16'd0));

    always @(posedge clk)
        assert (!ack_valid || (inflight != 0));

always @(posedge clk)
    assert (!repair_done || !outstanding ||
            (repair_q_tag[repair_head] != producer_tag));

endmodule
