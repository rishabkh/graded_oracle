module probe_table_lookup #(
    parameter integer WORD_BITS = 128,
    parameter integer DEPTH = 24
) (
    input  wire                 clk,
    input  wire                 i_req_valid,
    output wire                 o_req_ready,
    input  wire                 i_req_insert,
    input  wire [WORD_BITS-1:0] i_req_key,
    input  wire                 i_peer_req_valid,
    output wire                 o_peer_req_ready,
    input  wire [WORD_BITS-1:0] i_peer_req_key,
    output reg                  o_peer_rsp_valid,
    input  wire                 i_peer_rsp_ready,
    output reg  [WORD_BITS-1:0] o_peer_rsp_key,
    output reg                  o_peer_hit, o_peer_miss,

    input  wire                 i_clear,
    output wire                 o_clear_ready,

    output reg                  o_rsp_valid,
    input  wire                 i_rsp_ready,
    output reg  [WORD_BITS-1:0] o_rsp_key,
    output reg                  o_hit,
    output reg                  o_miss
);
    // Supported configurations have DEPTH >= 2 and WORD_BITS >= 3.
    localparam integer INDEX_BITS = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam integer COUNT_BITS = $clog2(DEPTH + 1);
    localparam integer LANE_BITS = WORD_BITS / 3;
    localparam integer CHANNELS = 2, PEER_DEPTH = 8;
    localparam integer PEER_PTR_BITS = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_BITS = $clog2(PEER_DEPTH + 1);

    localparam [1:0] PH_IDLE  = 2'b00;
    localparam [1:0] PH_READ  = 2'b01;
    localparam [1:0] PH_CHECK = 2'b10;

    localparam [INDEX_BITS-1:0] LAST_INDEX = INDEX_BITS'(DEPTH - 1);
    localparam [INDEX_BITS-1:0] INDEX_ONE = INDEX_BITS'(1);
    localparam [COUNT_BITS-1:0] DEPTH_COUNT = COUNT_BITS'(DEPTH);
    localparam [COUNT_BITS-1:0] COUNT_ONE = COUNT_BITS'(1);
    localparam [INDEX_BITS:0] HASH_DEPTH = (INDEX_BITS+1)'(DEPTH);

    reg [WORD_BITS-1:0] key_mem [0:DEPTH-1];
    reg [DEPTH-1:0] table_valid;
    reg [COUNT_BITS-1:0] used_count;

    reg [1:0] phase;
    reg [WORD_BITS-1:0] search_key;
    reg search_insert;
    reg [INDEX_BITS-1:0] probe_index;
    reg [COUNT_BITS-1:0] probes_left;

    reg [WORD_BITS-1:0] bucket_word;
    reg bucket_valid;
    reg [2:0] lane_match;
    reg before_clear;

    wire [WORD_BITS-1:0] selected_word;
    wire selected_valid;
    wire terminal_probe;
    wire response_space;
    reg [WORD_BITS-1:0] peer_fifo [0:PEER_DEPTH-1];
    reg [PEER_PTR_BITS-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_BITS-1:0] peer_count;
    reg [1:0] peer_phase;
    reg [INDEX_BITS-1:0] peer_index;
    reg [COUNT_BITS-1:0] peer_left;
    reg [WORD_BITS-1:0] peer_word;
    reg peer_bucket_valid;
    reg [2:0] peer_match;
    reg [$clog2(CHANNELS)-1:0] next_lane;
    wire [WORD_BITS-1:0] peer_key = peer_fifo[peer_rd];
    wire peer_space = !o_peer_rsp_valid || i_peer_rsp_ready;
    wire peer_terminal = !peer_bucket_valid || (&peer_match) || (peer_left <= COUNT_ONE);
    wire peer_push = i_peer_req_valid && o_peer_req_ready;
    wire peer_pop = (peer_phase == PH_CHECK) && peer_terminal && peer_space;
    wire lane0_write = (phase == PH_CHECK) && terminal_probe && response_space &&
                       search_insert && !bucket_valid && (used_count < DEPTH_COUNT);
    wire lane0_want = (phase == PH_READ) || lane0_write;
    wire lane1_want = (peer_phase == PH_READ);
    wire grant0 = lane0_want && (!lane1_want || !next_lane);
    wire grant1 = lane1_want && (!lane0_want || next_lane);

    assign selected_word = key_mem[grant1 ? peer_index : probe_index];
    assign selected_valid = table_valid[grant1 ? peer_index : probe_index];
    assign terminal_probe = !bucket_valid || (&lane_match) ||
                            (probes_left <= COUNT_ONE);
    assign response_space = !o_rsp_valid || i_rsp_ready;
    assign o_peer_req_ready = (peer_count < PEER_DEPTH) && !i_clear;

    // Full tables refuse insert commands, but still accept lookups.
    assign o_req_ready = (phase == PH_IDLE) && !i_clear &&
                         (!i_req_insert || (used_count < DEPTH_COUNT));

    // Clearing never cancels a request or an unconsumed response.
    assign o_clear_ready = (phase == PH_IDLE) && !o_rsp_valid &&
                           (peer_phase == PH_IDLE) && (peer_count == 0) && !o_peer_rsp_valid;

    // A lightweight address hash, followed by linear probing.
    function automatic [INDEX_BITS-1:0] bucket_hash;
        input [WORD_BITS-1:0] key;
        reg [INDEX_BITS:0] folded;
        integer bit_index;
        begin
            folded = {(INDEX_BITS+1){1'b0}};
            for (bit_index = 0; bit_index < WORD_BITS; bit_index = bit_index + 1)
                folded[bit_index % INDEX_BITS] =
                    folded[bit_index % INDEX_BITS] ^ key[bit_index];
            if (folded >= HASH_DEPTH)
                folded = folded - HASH_DEPTH;
            bucket_hash = folded[INDEX_BITS-1:0];
        end
    endfunction

    integer init_index;
    initial begin
        for (init_index = 0; init_index < DEPTH; init_index = init_index + 1)
            key_mem[init_index] = {WORD_BITS{1'b0}};
        table_valid = {DEPTH{1'b0}};
        used_count = {COUNT_BITS{1'b0}};
        phase = PH_IDLE;
        search_key = {WORD_BITS{1'b0}};
        search_insert = 1'b0;
        probe_index = {INDEX_BITS{1'b0}};
        probes_left = {COUNT_BITS{1'b0}};
        bucket_word = {WORD_BITS{1'b0}};
        bucket_valid = 1'b0;
        lane_match = 3'b000;
        before_clear = 1'b1;
        o_rsp_valid = 1'b0;
        o_rsp_key = {WORD_BITS{1'b0}};
        o_hit = 1'b0;
        o_miss = 1'b0;
        peer_rd = 0; peer_wr = 0; peer_count = 0;
        peer_phase = PH_IDLE;
        peer_index = 0; peer_left = 0;
        peer_word = {WORD_BITS{1'b0}};
        peer_bucket_valid = 1'b0; peer_match = 3'b000;
        next_lane = 0;
        o_peer_rsp_valid = 1'b0;
        o_peer_rsp_key = {WORD_BITS{1'b0}};
        o_peer_hit = 1'b0; o_peer_miss = 1'b0;
        for (init_index = 0; init_index < PEER_DEPTH; init_index = init_index + 1)
            peer_fifo[init_index] = {WORD_BITS{1'b0}};
    end

    // Each accepted command produces exactly one response. Insert commands
    // report whether the key existed before insertion; an absent key is
    // installed in the first empty bucket. A hit returns the stored key,
    // and a miss echoes the requested key.
    always @(posedge clk) begin
        if (o_rsp_valid && i_rsp_ready)
            o_rsp_valid <= 1'b0;

        case (phase)
            PH_IDLE: begin
                if (i_clear && o_clear_ready) begin
                    table_valid <= {DEPTH{1'b0}};
                    used_count <= {COUNT_BITS{1'b0}};
                    before_clear <= 1'b0;
                end else if (i_req_valid && o_req_ready) begin
                    search_key <= i_req_key;
                    search_insert <= i_req_insert;
                    probe_index <= bucket_hash(i_req_key);
                    probes_left <= DEPTH_COUNT;
                    phase <= PH_READ;
                end
            end

            PH_READ: begin
                if (grant0) begin
                // Registered memory sample and parallel key-compare lanes.
                bucket_word <= selected_word;
                bucket_valid <= selected_valid;
                lane_match[0] <=
                    (selected_word[LANE_BITS-1:0] ==
                     search_key[LANE_BITS-1:0]);
                lane_match[1] <=
                    (selected_word[2*LANE_BITS-1:LANE_BITS] ==
                     search_key[2*LANE_BITS-1:LANE_BITS]);
                lane_match[2] <=
                    (selected_word[WORD_BITS-1:2*LANE_BITS] ==
                     search_key[WORD_BITS-1:2*LANE_BITS]);
                phase <= PH_CHECK;
                end
            end

            PH_CHECK: begin
                if (terminal_probe) begin
                    if (response_space && (!lane0_write || grant0)) begin
                        // Positive detection uses registered compare lanes;
                        // negative detection uses the sampled bucket word.
                        o_hit <= bucket_valid && (&lane_match);
                        o_miss <= !bucket_valid || (bucket_word != search_key);
                        o_rsp_key <= (bucket_valid && (&lane_match)) ?
                                     bucket_word : search_key;
                        o_rsp_valid <= 1'b1;

                        if (search_insert && !bucket_valid &&
                            (used_count < DEPTH_COUNT)) begin
                            key_mem[probe_index] <= search_key;
                            table_valid[probe_index] <= 1'b1;
                            used_count <= used_count + COUNT_ONE;
                        end
                        phase <= PH_IDLE;
                    end
                    // A full response register stalls the completed probe.
                    // With response ready low, this state, its array, and
                    // every output register remain unchanged indefinitely.
                end else begin
                    if (probe_index == LAST_INDEX)
                        probe_index <= {INDEX_BITS{1'b0}};
                    else
                        probe_index <= probe_index + INDEX_ONE;
                    probes_left <= probes_left - COUNT_ONE;
                    phase <= PH_READ;
                end
            end

            default: phase <= PH_IDLE;
        endcase
    end

    always @(posedge clk) begin
        if (grant0 || grant1) next_lane <= grant0;
        if (peer_push) begin
            peer_fifo[peer_wr] <= i_peer_req_key;
            peer_wr <= peer_wr + 1'b1;
        end
        if (peer_pop) peer_rd <= peer_rd + 1'b1;
        if (peer_push && !peer_pop) peer_count <= peer_count + 1'b1;
        else if (!peer_push && peer_pop) peer_count <= peer_count - 1'b1;
        if (o_peer_rsp_valid && i_peer_rsp_ready) o_peer_rsp_valid <= 1'b0;
        case (peer_phase)
            PH_IDLE: if (peer_count != 0) begin
                peer_index <= bucket_hash(peer_key); peer_left <= DEPTH_COUNT;
                peer_phase <= PH_READ;
            end
            PH_READ: if (grant1) begin
                peer_word <= selected_word; peer_bucket_valid <= selected_valid;
                peer_match <= {(selected_word[WORD_BITS-1:2*LANE_BITS] == peer_key[WORD_BITS-1:2*LANE_BITS]),
                               (selected_word[2*LANE_BITS-1:LANE_BITS] == peer_key[2*LANE_BITS-1:LANE_BITS]),
                               (selected_word[LANE_BITS-1:0] == peer_key[LANE_BITS-1:0])};
                peer_phase <= PH_CHECK;
            end
            PH_CHECK: if (peer_space) begin
                if (peer_terminal) begin
                    o_peer_hit <= peer_bucket_valid && (&peer_match);
                    o_peer_miss <= !peer_bucket_valid || (peer_word != peer_key);
                    o_peer_rsp_key <= (peer_bucket_valid && (&peer_match)) ? peer_word : peer_key;
                    o_peer_rsp_valid <= 1'b1; peer_phase <= PH_IDLE;
                end else begin
                    peer_index <= (peer_index == LAST_INDEX) ? {INDEX_BITS{1'b0}} : peer_index + INDEX_ONE;
                    peer_left <= peer_left - COUNT_ONE; peer_phase <= PH_READ;
                end
            end
            default: peer_phase <= PH_IDLE;
        endcase
    end

    always @(posedge clk)
        if ((peer_phase == PH_CHECK) && peer_space && peer_bucket_valid)
            assert ((&peer_match) == (key_mem[peer_index] == peer_key));

    // Response generation does not require receiver ready when the response
    // register is empty. Once valid, response data and status hold until read.
    // The scope ends permanently at the first accepted table-clear event.
    always @(posedge clk)
        assert (!before_clear || !(o_hit && o_miss));
endmodule
