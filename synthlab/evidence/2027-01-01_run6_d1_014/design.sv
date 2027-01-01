module unified_prf_deadline #(
    parameter integer ENTRIES = 64,
    parameter integer TAG_W = $clog2(ENTRIES)
) (
    input  wire                 clk,
    input  wire                 ce,

    input  wire                 req_valid,
    output wire                 req_ready,
    input  wire [TAG_W-1:0]     req_tag,
    input  wire [15:0]          req_data,
    input  wire [15:0]          req_limit,
    input  wire                 req_retire,

    output wire                 ack_valid,
    output wire [TAG_W-1:0]     ack_tag,
    output wire [15:0]          ack_data,
    output wire                 ack_retire,

    input  wire [TAG_W-1:0]     src0_tag,
    output wire [15:0]          src0_data,
    output wire                 src0_ready,
    output wire                 src0_committed,
    input  wire [TAG_W-1:0]     src1_tag,
    output wire [15:0]          src1_data,
    output wire                 src1_ready,
    output wire                 src1_committed,
    input  wire                 peer_valid,
    output wire                 peer_ready,
    input  wire [TAG_W-1:0]     peer_tag,
    input  wire [15:0]          peer_data,
    output wire                 peer_done,
    output wire [TAG_W-1:0]     peer_done_tag
);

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
    localparam integer CHANNELS = 2, PEER_DEPTH = 8;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    reg [TAG_W-1:0] peer_q_tag [0:PEER_DEPTH-1];
    reg [15:0] peer_q_data [0:PEER_DEPTH-1];
    reg [PEER_DEPTH-1:0] peer_blocked;
    reg [PEER_PTR_W-1:0] peer_head, peer_tail;
    reg [PEER_PTR_W:0] peer_count;
    reg [$clog2(CHANNELS)-1:0] rr_next;
    integer peer_idx;
    wire peer_push, peer_pop;
    assign peer_ready = ce && (peer_count < PEER_DEPTH);
    assign peer_push = peer_valid && peer_ready;
    assign peer_pop = ce && (peer_count != 0) && !peer_blocked[peer_head] &&
                      (!(outstanding || req_valid) || (rr_next == 1'b1));
    assign peer_done = peer_pop;
    assign peer_done_tag = peer_q_tag[peer_head];

    wire take_req;
    assign req_ready = ce && !outstanding && !peer_pop;
    assign take_req = req_valid && req_ready;

    // The completion observation port has an always-ready sink. Each accepted
    // command produces one acknowledgement; no further request is required.
    assign ack_valid = ce && !peer_pop && outstanding && ready_bits[dest_tag];
    assign ack_tag = dest_tag;
    assign ack_data = phys_value[dest_tag];
    assign ack_retire = retire_on_ack;

    // Two independent operand-read/wakeup ports share the unified value array.
    assign src0_data = phys_value[src0_tag];
    assign src0_ready = ready_bits[src0_tag];
    assign src0_committed = ready_bits[src0_tag] && committed_bits[src0_tag];
    assign src1_data = phys_value[src1_tag];
    assign src1_ready = ready_bits[src1_tag];
    assign src1_committed = ready_bits[src1_tag] && committed_bits[src1_tag];

    integer init_idx;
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
        peer_count = {(PEER_PTR_W+1){1'b0}};
        peer_blocked = {PEER_DEPTH{1'b0}};
        rr_next = 1'b0;
        for (init_idx = 0; init_idx < PEER_DEPTH; init_idx = init_idx + 1) begin
            peer_q_tag[init_idx] = {TAG_W{1'b0}};
            peer_q_data[init_idx] = 16'd0;
        end
        for (init_idx = 0; init_idx < ENTRIES; init_idx = init_idx + 1)
            phys_value[init_idx] = 16'd0;
    end
    always @(posedge clk) begin
        if (ce) begin
            if (peer_pop) rr_next <= 1'b0;
            else if (outstanding || req_valid) rr_next <= 1'b1;
            if (take_req)
                for (peer_idx = 0; peer_idx < PEER_DEPTH; peer_idx = peer_idx + 1)
                    peer_blocked[peer_idx] <= (peer_q_tag[peer_idx] == req_tag);
            else if (ack_valid)
                peer_blocked <= {PEER_DEPTH{1'b0}};
            if (peer_push) begin
                peer_q_tag[peer_tail] <= peer_tag;
                peer_q_data[peer_tail] <= peer_data;
                peer_blocked[peer_tail] <= take_req ? (peer_tag == req_tag) :
                    (outstanding && !ack_valid && (peer_tag == producer_tag));
                peer_tail <= peer_tail + 1'b1;
            end
            if (peer_pop) peer_head <= peer_head + 1'b1;
            case ({peer_push, peer_pop})
                2'b10: peer_count <= peer_count + 1'b1;
                2'b01: peer_count <= peer_count - 1'b1;
            endcase
        end
    end

    // ce is the global service clock enable: low freezes every state element.
    // Latency and the watchdog bound are measured in enabled service cycles.
    always @(posedge clk) begin
        if (ce) begin
            if (peer_pop) begin
                phys_value[peer_q_tag[peer_head]] <= peer_q_data[peer_head];
                ready_bits[peer_q_tag[peer_head]] <= 1'b1;
                committed_bits[peer_q_tag[peer_head]] <= 1'b0;
            end else begin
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
    end

    always @(posedge clk)
        assert (!before_first_retire || !outstanding || (countdown != 16'd0));
    always @(posedge clk)
        assert (!peer_pop || !outstanding || (peer_q_tag[peer_head] != dest_tag));

endmodule
