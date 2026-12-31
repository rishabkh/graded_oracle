module serial_dma_burst_issue #(
    parameter integer WORD_W = 32
) (
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire                  cmd_valid,
    output wire                  cmd_ready,
    input  wire [WORD_W-1:0]     cmd_base_word,
    input  wire [WORD_W-1:0]     cmd_beats,
    input  wire                  peer_valid,
    output wire                  peer_ready,
    input  wire [WORD_W-1:0]     peer_word_addr,
    output wire                  rd_peer,
    output reg  [WORD_W:0]       pending_work,

    output wire                  rd_valid,
    input  wire                  rd_ready,
    output wire [WORD_W-1:0]     rd_word_addr,
    output wire                  busy,
    output reg                   burst_done
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE  = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam integer CHANNELS = 2, PEER_DEPTH = 8, PEER_PTR_W = $clog2(PEER_DEPTH);
    reg [WORD_W-1:0] peer_q [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_PTR_W:0] peer_count;
    reg [$clog2(CHANNELS)-1:0] turn, held_lane;
    reg locked;
    integer k;
    wire peer_waiting = (peer_count != 0);
    wire select_peer = peer_waiting && (!busy || (locked ? held_lane : turn));
    wire peer_push = peer_valid && peer_ready, peer_pop = rd_valid && rd_ready && rd_peer;
    assign peer_ready = (peer_count < PEER_DEPTH);
    assign rd_peer = select_peer;

    reg [WORD_W-1:0] beats_remaining;
    reg [WORD_W-1:0] burst_beats;
    reg [WORD_W-1:0] beats_issued;
    reg [WORD_W-1:0] base_word;
    reg [WORD_W-1:0] cursor;
    reg [WORD_W-1:0] limit_word;

    // Read-address issuing side of a serial-channel DMA engine.
    // Addresses are word indices and wrap at the address width.
    // Completion means every address beat has been accepted.
    assign busy         = (beats_remaining != ZERO);
    assign cmd_ready    = !busy;
    assign rd_valid     = busy || peer_waiting;
    assign rd_word_addr = rd_peer ? peer_q[peer_rd] : cursor;

    initial begin
        beats_remaining = ZERO;
        burst_beats     = ZERO;
        beats_issued    = ZERO;
        base_word       = ZERO;
        cursor          = ZERO;
        limit_word      = ZERO;
        burst_done      = 1'b0;
        peer_rd = 0; peer_wr = 0; peer_count = 0;
        turn = 0; held_lane = 0; locked = 0; pending_work = 0;
        for (k = 0; k < PEER_DEPTH; k = k + 1) peer_q[k] = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            beats_remaining <= ZERO;
            burst_beats     <= ZERO;
            beats_issued    <= ZERO;
            base_word       <= ZERO;
            cursor          <= ZERO;
            limit_word      <= ZERO;
            burst_done      <= 1'b0;
        end else if (cmd_valid && cmd_ready) begin
            beats_remaining <= cmd_beats;
            burst_beats     <= cmd_beats;
            beats_issued    <= ZERO;
            base_word       <= cmd_base_word;
            cursor          <= cmd_base_word;
            limit_word      <= cmd_base_word + cmd_beats;
            // A zero-length command completes without issuing a beat.
            burst_done      <= (cmd_beats == ZERO);
        end else if (rd_valid && rd_ready && !rd_peer) begin
            beats_remaining <= beats_remaining - ONE;
            beats_issued    <= beats_issued + ONE;
            cursor          <= cursor + ONE;
            // Address-side completion is independent of the down-counter.
            burst_done      <= ((cursor + ONE) == limit_word);
        end
        // Without a command or a lane-zero transfer, the DMA state holds.
        // Back-pressure also holds rd_valid and rd_word_addr steady.
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            peer_rd <= 0; peer_wr <= 0; peer_count <= 0;
            turn <= 0; held_lane <= 0; locked <= 0; pending_work <= 0;
            for (k = 0; k < PEER_DEPTH; k = k + 1) peer_q[k] <= ZERO;
        end else begin
            if (peer_push) begin peer_q[peer_wr] <= peer_word_addr; peer_wr <= peer_wr + 1'b1; end
            if (peer_pop) peer_rd <= peer_rd + 1'b1;
            peer_count <= peer_count + peer_push - peer_pop;
            pending_work <= pending_work + ((cmd_valid && cmd_ready) ? {1'b0, cmd_beats} : {1'b0, ZERO}) + peer_push - (rd_valid && rd_ready);
            if (rd_valid && !rd_ready) begin locked <= 1'b1; held_lane <= rd_peer; end
            if (rd_valid && rd_ready) begin locked <= 1'b0; turn <= !rd_peer; end
        end
    end
    always @(*) assert (pending_work <= ({1'b0, beats_remaining} + PEER_DEPTH));

    // Absence: an active burst and completed burst never coexist.
    always @(*) assert (!(busy && burst_done));
endmodule