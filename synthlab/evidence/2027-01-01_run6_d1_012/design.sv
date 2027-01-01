module forwarded_pixel_buffer #(
    parameter integer DATA_W = 32'd8,
    parameter integer INDEX_W = 32'd8,
    parameter integer DEPTH = 32'd64,
    parameter integer PEER_DEPTH = 32'd5
) (
    input  wire                  clk,
    input  wire                  sample_clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  in_valid,
    input  wire [DATA_W-1:0]     in_pixel,
    output wire                  in_ready,
    input  wire                  out_ready,
    output wire                  out_valid,
    output reg  [DATA_W-1:0]     out_pixel,
    input  wire                  window_open,
    input  wire                  window_close,
    input  wire                  peer_in_valid,
    input  wire [DATA_W-1:0]      peer_in_pixel,
    output wire                  peer_in_ready,
    output wire                  out_peer
);
    localparam [INDEX_W-1:0] LAST_SLOT = DEPTH - 32'd1;
    localparam [INDEX_W-1:0] SLOT_ONE =
        {{(INDEX_W-1){1'b0}}, 1'b1};
    localparam integer CHANNELS = 2;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);

    // Rotating dual-clock storage with one transaction in flight.
    // Every slot is used, but stop-and-wait ownership prevents overwrite.
    reg [DATA_W-1:0] pixel_store [0:DEPTH-1];
    reg [INDEX_W-1:0] slot;

    // Forwarded-clock capture registers and earlier-acceptance shadow.
    reg [DATA_W-1:0] capture_pixel;
    reg [DATA_W-1:0] capture_history;
    reg capture_pending;
    reg request_toggle;
    (* async_reg = "true" *) reg ack_sync1;
    (* async_reg = "true" *) reg ack_sync2;

    // Local-clock synchronizers, RAM read register and presentation stage.
    (* async_reg = "true" *) reg req_sync1;
    (* async_reg = "true" *) reg req_sync2;
    reg acknowledge;
    reg [DATA_W-1:0] read_pixel;
    reg read_valid;
    reg present_valid;
    reg window;
    reg pv;
    reg [DATA_W-1:0] peer_fifo [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [DATA_W-1:0] peer_read_pixel;
    reg peer_read_valid, peer_present;
    reg [$clog2(CHANNELS)-1:0] output_turn;
    wire [DATA_W-1:0] peer_head = peer_fifo[peer_rd];
    wire choose_peer = peer_read_valid && (!read_valid || output_turn);
    wire peer_push = peer_in_valid && peer_in_ready;
    wire peer_pop = i_ce && peer_present && out_ready;

    initial begin
        slot = LAST_SLOT;
        capture_pixel = {DATA_W{1'b0}};
        capture_history = {DATA_W{1'b0}};
        capture_pending = 1'b0;
        request_toggle = 1'b0;
        ack_sync1 = 1'b0;
        ack_sync2 = 1'b0;
        req_sync1 = 1'b0;
        req_sync2 = 1'b0;
        acknowledge = 1'b0;
        read_pixel = {DATA_W{1'b0}};
        read_valid = 1'b0;
        present_valid = 1'b0;
        out_pixel = {DATA_W{1'b0}};
        window = 1'b0;
        pv = 1'b0;
        peer_rd = {PEER_PTR_W{1'b0}};
        peer_wr = {PEER_PTR_W{1'b0}};
        peer_count = {PEER_COUNT_W{1'b0}};
        peer_read_pixel = {DATA_W{1'b0}};
        peer_read_valid = 1'b0;
        peer_present = 1'b0;
        output_turn = 1'b0;
    end

    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : initialize_slots
            initial pixel_store[g] = {DATA_W{1'b0}};
        end
        for (g = 0; g < PEER_DEPTH; g = g + 1) begin : initialize_peer_slots
            initial peer_fifo[g] = {DATA_W{1'b0}};
        end
    endgenerate

    // Transfers are qualified by the shared clock enable.
    assign in_ready = i_ce && !capture_pending &&
                      (request_toggle == ack_sync2);
    assign out_valid = i_ce && (present_valid || peer_present);
    assign peer_in_ready = i_ce && (peer_count < PEER_DEPTH);
    assign out_peer = peer_present;

    always @(posedge clk)
        if (pv && peer_present)
            assert (out_pixel == $past(peer_head));

    always @(posedge sample_clk or negedge rst_n) begin
        if (!rst_n) begin
            slot <= LAST_SLOT;
            capture_pixel <= {DATA_W{1'b0}};
            capture_history <= {DATA_W{1'b0}};
            capture_pending <= 1'b0;
            request_toggle <= 1'b0;
            ack_sync1 <= 1'b0;
            ack_sync2 <= 1'b0;
            for (integer j = 0; j < DEPTH; j = j + 1)
                pixel_store[j] <= {DATA_W{1'b0}};
        end else if (i_ce) begin
            ack_sync1 <= acknowledge;
            ack_sync2 <= ack_sync1;

            if (capture_pending) begin
                // Publish only after the captured word reaches its slot.
                pixel_store[slot] <= capture_pixel;
                request_toggle <= !request_toggle;
                capture_pending <= 1'b0;
            end else if (in_valid && in_ready) begin
                if (slot == LAST_SLOT)
                    slot <= {INDEX_W{1'b0}};
                else
                    slot <= slot + SLOT_ONE;
                capture_pixel <= in_pixel;
                capture_history <= in_pixel;
                capture_pending <= 1'b1;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_sync1 <= 1'b0;
            req_sync2 <= 1'b0;
            acknowledge <= 1'b0;
            read_pixel <= {DATA_W{1'b0}};
            read_valid <= 1'b0;
            present_valid <= 1'b0;
            out_pixel <= {DATA_W{1'b0}};
            window <= 1'b0;
            pv <= 1'b0;
            peer_rd <= {PEER_PTR_W{1'b0}};
            peer_wr <= {PEER_PTR_W{1'b0}};
            peer_count <= {PEER_COUNT_W{1'b0}};
            peer_read_pixel <= {DATA_W{1'b0}};
            peer_read_valid <= 1'b0;
            peer_present <= 1'b0;
            output_turn <= 1'b0;
            for (integer j = 0; j < PEER_DEPTH; j = j + 1)
                peer_fifo[j] <= {DATA_W{1'b0}};
        end else if (i_ce) begin
            req_sync1 <= request_toggle;
            req_sync2 <= req_sync1;
            pv <= 1'b1;
            if (peer_push) begin
                peer_fifo[peer_wr] <= peer_in_pixel;
                peer_wr <= (peer_wr == PEER_DEPTH-1) ? {PEER_PTR_W{1'b0}} : peer_wr + 1'b1;
            end
            if (peer_pop)
                peer_rd <= (peer_rd == PEER_DEPTH-1) ? {PEER_PTR_W{1'b0}} : peer_rd + 1'b1;
            case ({peer_push, peer_pop})
                2'b10: peer_count <= peer_count + 1'b1;
                2'b01: peer_count <= peer_count - 1'b1;
            endcase
            if (!peer_read_valid && !peer_present && (peer_count != 0)) begin
                peer_read_pixel <= peer_head;
                peer_read_valid <= 1'b1;
            end

            // Q opens the scope; R closes it. Both may recur.
            if (window_close)
                window <= 1'b0;
            else if (window_open)
                window <= 1'b1;
            if (!read_valid && !present_valid && (req_sync2 != acknowledge)) begin
                // The source holds the bundled address and data until ACK.
                read_pixel <= pixel_store[slot];
                read_valid <= 1'b1;
            end

            if (peer_present) begin
                if (out_ready)
                    peer_present <= 1'b0;
            end else if (present_valid) begin
                if (out_ready) begin
                    present_valid <= 1'b0;
                    acknowledge <= req_sync2;
                end
            end else if (choose_peer) begin
                out_pixel <= peer_read_pixel;
                peer_present <= 1'b1;
                peer_read_valid <= 1'b0;
                output_turn <= 1'b0;
            end else if (read_valid) begin
                // An empty presentation stage fills without out_ready.
                out_pixel <= read_pixel;
                present_valid <= 1'b1;
                read_valid <= 1'b0;
                output_turn <= 1'b1;
            end
        end
    end

    // Within the latched scope, presentation must be preceded by capture
    // of this pixel, as recorded at the previous local-clock sample.
    always @(posedge clk)
        if (pv && window && present_valid)
            assert (out_pixel == $past(capture_history));
endmodule
