module coefficient_job_zigzag #(
    parameter integer DATA_W = 32'd32,
    parameter integer SIDE = 32'd4,
    parameter integer DEPTH = SIDE * SIDE,
    parameter integer PEER_DEPTH = 32'd7
) (
    input  wire                         clk,
    input  wire                         in_valid,
    output wire                         in_ready,
    input  wire [DEPTH*DATA_W-1:0]       in_coefficients,
    output wire                         out_valid,
    input  wire                         out_ready,
    output wire [DATA_W-1:0]             out_coefficient,
    output wire [31:0]                   out_scan_group,
    output wire [31:0]                   out_scan_lane,
    input  wire                         peer_valid,
    output wire                         peer_ready,
    input  wire [DATA_W-1:0]             peer_coefficient,
    output wire                         out_peer,
    output wire [$clog2(DEPTH+PEER_DEPTH+1)-1:0] pending_coefficients
);
    // Supported configurations have DEPTH == SIDE*SIDE.
    // One input transaction contains an entire raster-ordered block.
    // The default specializes the scan to sixteen 32-bit coefficients.
    localparam [31:0] BLOCK_WORDS = DEPTH;
    localparam [31:0] SIDE_WORDS = SIDE;
    localparam [31:0] LAST_LANE = SIDE_WORDS - 32'd1;
    localparam integer CHANNELS = 2;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
    localparam integer PENDING_W = $clog2(DEPTH + PEER_DEPTH + 1);

    reg [DATA_W-1:0] block_mem [0:DEPTH-1];
    wire [31:0] sequence_rom [0:DEPTH-1];

    reg [31:0] retired_words;
    reg [31:0] block_origin;
    reg [31:0] scan_index;
    reg [31:0] scan_row;
    reg [31:0] scan_col;
    reg active;
    reg armed;
    reg [DATA_W-1:0] peer_mem [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [PENDING_W-1:0] pending_words;
    reg [$clog2(CHANNELS)-1:0] next_lane;
    integer p;

    // A wrapping lifetime counter and its block-start snapshot track
    // released storage slots without resetting the lifetime counter.
    wire [31:0] released_slots = retired_words - block_origin;
    wire primary_request = active || ((released_slots == BLOCK_WORDS) && in_valid);
    wire peer_selected = (peer_count != 0) && (!primary_request || (next_lane == 1'b1));
    wire peer_push = peer_valid && peer_ready;
    wire peer_pop = peer_selected && out_ready;

    assign in_ready = (released_slots == BLOCK_WORDS) && !peer_selected;
    assign out_valid = active || peer_selected;
    assign out_coefficient = peer_selected ? peer_mem[peer_rd] : block_mem[sequence_rom[scan_index]];
    assign peer_ready = (peer_count < PEER_DEPTH) || peer_pop;
    assign out_peer = peer_selected;
    assign pending_coefficients = pending_words;

    // These tags identify groups and lanes in the scan schedule,
    // rather than the raster coordinates of the selected coefficient.
    assign out_scan_group = scan_row;
    assign out_scan_lane = scan_col;

    // Elaborated into a constant diagonal-zigzag index-sequence ROM.
    function automatic [31:0] zigzag_entry;
        input integer ordinal;
        integer diagonal;
        integer lane;
        integer row_number;
        integer column_number;
        integer position;
        begin
            zigzag_entry = 32'd0;
            position = 32'd0;
            for (diagonal = 32'd0;
                 diagonal < (32'd2 * SIDE - 32'd1);
                 diagonal = diagonal + 32'd1) begin
                for (lane = 32'd0; lane < SIDE;
                     lane = lane + 32'd1) begin
                    if ((diagonal % 32'd2) == 32'd0)
                        row_number = SIDE - 32'd1 - lane;
                    else
                        row_number = lane;
                    column_number = diagonal - row_number;
                    if ((column_number >= 32'sd0) &&
                        (column_number < SIDE)) begin
                        if (position == ordinal)
                            zigzag_entry = row_number * SIDE + column_number;
                        position = position + 32'd1;
                    end
                end
            end
        end
    endfunction

    genvar g;
    generate
        for (g = 32'd0; g < DEPTH; g = g + 32'd1) begin : coefficient_storage
            assign sequence_rom[g] = zigzag_entry(g);
            initial block_mem[g] = {DATA_W{1'b0}};
            always @(posedge clk) begin
                if (in_valid && in_ready)
                    block_mem[g] <= in_coefficients[g*DATA_W +: DATA_W];
            end
        end
    endgenerate

    initial begin
        retired_words = 32'd0;
        block_origin = 32'd0 - BLOCK_WORDS;
        scan_index = 32'd0;
        scan_row = 32'd0;
        scan_col = 32'd0;
        active = 1'b0;
        armed = 1'b0;
        peer_rd = {PEER_PTR_W{1'b0}};
        peer_wr = {PEER_PTR_W{1'b0}};
        peer_count = {PEER_COUNT_W{1'b0}};
        pending_words = {PENDING_W{1'b0}};
        next_lane = 1'b0;
        for (p = 0; p < PEER_DEPTH; p = p + 1)
            peer_mem[p] = {DATA_W{1'b0}};
    end

    always @(posedge clk) begin
        if (peer_push) begin
            peer_mem[peer_wr] <= peer_coefficient;
            peer_wr <= (peer_wr == PEER_DEPTH - 1) ? {PEER_PTR_W{1'b0}} : peer_wr + 1'b1;
        end
        if (peer_pop)
            peer_rd <= (peer_rd == PEER_DEPTH - 1) ? {PEER_PTR_W{1'b0}} : peer_rd + 1'b1;
        case ({peer_push, peer_pop})
            2'b10: peer_count <= peer_count + 1'b1;
            2'b01: peer_count <= peer_count - 1'b1;
        endcase
        if (out_valid)
            next_lane <= out_ready ? !peer_selected : peer_selected;
        else if (in_valid && in_ready)
            next_lane <= 1'b1;
        pending_words <= pending_words + ((in_valid && in_ready) ? BLOCK_WORDS : 32'd0)
                         + (peer_push ? 32'd1 : 32'd0)
                         - ((out_valid && out_ready) ? 32'd1 : 32'd0);
    end

    // With both input valids low and out_ready=0, every state element holds.
    // A complete block retains its scan state until its final word leaves;
    // arbitration pauses that scan while peer coefficients use the output.
    always @(posedge clk) begin
        if (in_valid && in_ready) begin
            block_origin <= retired_words;
            scan_index <= 32'd0;
            scan_row <= 32'd0;
            scan_col <= 32'd0;
            active <= 1'b1;
            armed <= 1'b1;
        end else if (out_valid && out_ready && !peer_selected) begin
            retired_words <= retired_words + 32'd1;
            if ((scan_row == LAST_LANE) &&
                (scan_col == LAST_LANE)) begin
                scan_index <= 32'd0;
                scan_row <= 32'd0;
                scan_col <= 32'd0;
                active <= 1'b0;
            end else begin
                scan_index <= scan_index + 32'd1;
                if (scan_col == LAST_LANE) begin
                    scan_col <= 32'd0;
                    scan_row <= scan_row + 32'd1;
                end else begin
                    scan_col <= scan_col + 32'd1;
                end
            end
        end
    end

    // After the first accepted job, input and output ownership of the
    // coefficient block must never be offered simultaneously.
    always @(*) begin
        if (armed)
            assert (!(in_ready && out_valid));
    end

    always @(*) begin
        assert (pending_words >= (BLOCK_WORDS - released_slots));
    end
endmodule
