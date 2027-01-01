module aperture_cam_response32 #(
    parameter integer ENTRIES = 32'd16,
    parameter integer DATA_W  = 32'd32
) (
    input  wire                     clk,
    input  wire                     ce,
    input  wire                     cfg_write,
    input  wire [ENTRIES-1:0]       cfg_select,
    input  wire [DATA_W-1:0]        cfg_lower,
    input  wire [DATA_W-1:0]        cfg_upper,
    input  wire                     cfg_valid,
    input  wire                     query_valid,
    input  wire [DATA_W-1:0]        query_key,
    output reg                      response_valid,
    output reg  [DATA_W-1:0]        response_key,
    output reg  [ENTRIES-1:0]       response_matches,
    output reg  [DATA_W-1:0]        response_offset,
    output reg  [DATA_W-1:0]        response_tail,
    input  wire                     peer_query_valid,
    input  wire [DATA_W-1:0]        peer_query_key,
    output wire                     query_ready,
    output wire                     peer_query_ready,
    output wire                     query_idle,
    output reg  [31:0]              accepted_seq,
    output reg  [31:0]              peer_completed_seq,
    output reg                      peer_response_valid,
    output reg  [DATA_W-1:0]        peer_response_key,
    output reg  [ENTRIES-1:0]       peer_response_matches,
    output reg  [DATA_W-1:0]        peer_response_offset,
    output reg  [DATA_W-1:0]        peer_response_tail
);
    localparam [DATA_W-1:0] DATA_ZERO = {DATA_W{1'b0}};
    localparam integer CHANNELS = 2, PEER_DEPTH = 6;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
    reg [DATA_W-1:0] peer_q [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [$clog2(CHANNELS)-1:0] next_lane;
    wire peer_pending = peer_count != 0;
    wire use_peer = peer_pending && (!query_valid || next_lane == 1'b1);
    wire use_query = query_valid && (!peer_pending || next_lane == 1'b0);
    assign query_ready = ce && (!peer_pending || next_lane == 1'b0);
    assign peer_query_ready = ce && peer_count < PEER_DEPTH;
    wire peer_push = peer_query_valid && peer_query_ready;
    wire [DATA_W-1:0] cam_key = use_peer ? peer_q[peer_rd] : query_key;

    reg [DATA_W-1:0] lower_bound [0:ENTRIES-1];
    reg [DATA_W-1:0] upper_bound [0:ENTRIES-1];
    reg [ENTRIES-1:0] entry_valid;
    wire [ENTRIES-1:0] cam_match;

    // Configuration is a masked write, including optional invalidation.
    // Queries concurrent with a write observe the previous descriptor values.
    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : cam_entries
            initial begin
                lower_bound[g] = DATA_ZERO;
                upper_bound[g] = DATA_ZERO;
                entry_valid[g] = 1'b0;
            end
            always @(posedge clk) begin
                if (ce && cfg_write && cfg_select[g]) begin
                    lower_bound[g] <= cfg_lower;
                    upper_bound[g] <= cfg_upper;
                    entry_valid[g] <= cfg_valid;
                end
            end
            assign cam_match[g] = entry_valid[g]
                                && lower_bound[g] <= cam_key
                                && cam_key <= upper_bound[g];
        end
    endgenerate

    // All entries compare in parallel. The highest matching entry supplies
    // the aperture-relative offset; the response also carries every match.
    reg [DATA_W-1:0] selected_low, selected_high;
    always @(*) begin
        selected_low = DATA_ZERO;
        selected_high = DATA_ZERO;
        for (integer j = 0; j < ENTRIES; j = j + 1) begin
            if (cam_match[j]) begin
                selected_low = lower_bound[j];
                selected_high = upper_bound[j];
            end
        end
    end

    reg v0, hit0;
    reg [DATA_W-1:0] key0, low0, high0;
    reg [ENTRIES-1:0] mask0;
    reg [31:0] remaining0;

    reg v1, hit1;
    reg [DATA_W-1:0] key1, offset1, span1;
    reg [ENTRIES-1:0] mask1;
    reg [31:0] remaining1;

    reg v2, hit2;
    reg [DATA_W-1:0] key2, offset2, tail2, span2;
    reg [ENTRIES-1:0] mask2;
    reg [31:0] remaining2;

    reg armed, past_valid;
    reg [31:0] completed_seq, deadline_seq;
    assign query_idle = accepted_seq == completed_seq + peer_completed_seq;
    wire range_result_ok = !hit2 || tail2 <= span2;

    initial begin
        v0 = 1'b0;
        hit0 = 1'b0;
        key0 = DATA_ZERO;
        low0 = DATA_ZERO;
        high0 = DATA_ZERO;
        mask0 = {ENTRIES{1'b0}};
        remaining0 = 32'd0;
        v1 = 1'b0;
        hit1 = 1'b0;
        key1 = DATA_ZERO;
        offset1 = DATA_ZERO;
        span1 = DATA_ZERO;
        mask1 = {ENTRIES{1'b0}};
        remaining1 = 32'd0;
        v2 = 1'b0;
        hit2 = 1'b0;
        key2 = DATA_ZERO;
        offset2 = DATA_ZERO;
        tail2 = DATA_ZERO;
        span2 = DATA_ZERO;
        mask2 = {ENTRIES{1'b0}};
        remaining2 = 32'd0;
        armed = 1'b0;
        past_valid = 1'b0;
        completed_seq = 32'd0;
        deadline_seq = 32'd0;
        response_valid = 1'b0;
        response_key = DATA_ZERO;
        response_matches = {ENTRIES{1'b0}};
        response_offset = DATA_ZERO;
        response_tail = DATA_ZERO;
    end

    // An enabled query_valid/query_ready handshake accepts queries, including misses.
    // Arbitration pauses issue only; accepted queries continue advancing.
    // Deadlines are measured in enabled cycles; ce=0 freezes all state.
    always @(posedge clk) begin
        if (ce) begin
            past_valid <= 1'b1;
            if (use_query)
                armed <= 1'b1;

            v0 <= use_query;
            remaining0 <= use_query ? 32'd3 : 32'd0;
            if (use_query) begin
                hit0 <= |cam_match;
                key0 <= query_key;
                low0 <= selected_low;
                high0 <= selected_high;
                mask0 <= cam_match;
            end

            v1 <= v0;
            remaining1 <= v0 ? remaining0 - 32'd1 : 32'd0;
            if (v0) begin
                hit1 <= hit0;
                key1 <= key0;
                mask1 <= mask0;
                offset1 <= hit0 ? key0 - low0 : DATA_ZERO;
                span1 <= hit0 ? high0 - low0 : DATA_ZERO;
            end

            v2 <= v1;
            remaining2 <= v1 ? remaining1 - 32'd1 : 32'd0;
            if (v1) begin
                hit2 <= hit1;
                key2 <= key1;
                mask2 <= mask1;
                offset2 <= offset1;
                span2 <= span1;
                tail2 <= span1 - offset1;
            end

            // Check the aperture-relative result before publishing it.
            // A miss is itself a completed query and produces a response.
            response_valid <= v2 && range_result_ok;
            if (v2 && range_result_ok) begin
                response_key <= key2;
                response_matches <= mask2;
                response_offset <= offset2;
                response_tail <= tail2;
                completed_seq <= completed_seq + 32'd1;
            end

            // This is the edge on which the carried countdown reaches zero.
            if (v2 && remaining2 == 32'd1)
                deadline_seq <= deadline_seq + 32'd1;
        end
    end

    // After the first accepted query, a deadline must never pass without
    // completion of that pipeline slot. With one slot retiring per edge,
    // an unchanged completion counter requires an unchanged deadline counter.
    always @(posedge clk) begin
        if (past_valid && armed && $stable(completed_seq))
            assert ($stable(deadline_seq));
    end

    // Buffered peer searches take turns with direct searches at the CAM port.
    initial begin
        peer_rd = {PEER_PTR_W{1'b0}};
        peer_wr = {PEER_PTR_W{1'b0}};
        peer_count = {PEER_COUNT_W{1'b0}};
        next_lane = 1'b0;
        accepted_seq = 32'd0;
        peer_completed_seq = 32'd0;
        peer_response_valid = 1'b0;
        peer_response_key = DATA_ZERO;
        peer_response_matches = {ENTRIES{1'b0}};
        peer_response_offset = DATA_ZERO;
        peer_response_tail = DATA_ZERO;
        for (integer p = 0; p < PEER_DEPTH; p = p + 1)
            peer_q[p] = DATA_ZERO;
    end
    always @(posedge clk) begin
        if (ce) begin
            peer_response_valid <= use_peer;
            accepted_seq <= accepted_seq + (use_query ? 32'd1 : 32'd0)
                                         + (peer_push ? 32'd1 : 32'd0);
            if (use_query || use_peer)
                next_lane <= use_query ? 1'b1 : 1'b0;
            case ({peer_push, use_peer})
                2'b10: peer_count <= peer_count + 1'b1;
                2'b01: peer_count <= peer_count - 1'b1;
                default: ;
            endcase
            if (peer_push) begin
                peer_q[peer_wr] <= peer_query_key;
                peer_wr <= peer_wr == PEER_DEPTH-1 ? {PEER_PTR_W{1'b0}} : peer_wr + 1'b1;
            end
            if (use_peer) begin
                peer_rd <= peer_rd == PEER_DEPTH-1 ? {PEER_PTR_W{1'b0}} : peer_rd + 1'b1;
                peer_completed_seq <= peer_completed_seq + 32'd1;
                peer_response_key <= cam_key;
                peer_response_matches <= cam_match;
                peer_response_offset <= (|cam_match) ? cam_key - selected_low : DATA_ZERO;
                peer_response_tail <= (|cam_match) ? selected_high - cam_key : DATA_ZERO;
            end
        end
    end
    // Idle permits descriptor maintenance without unpublished queries remaining.
    always @(posedge clk) begin
        if (ce && past_valid && query_idle)
            assert (!v0 && !v1 && !v2 && peer_count == 0);
    end
endmodule
