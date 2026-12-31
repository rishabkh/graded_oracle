module dispatch_ingress_queue #(
    parameter integer WORD_W = 32,
    parameter integer ENTRIES = 6
) (
    input  wire clk,
    input  wire i_valid,
    output wire i_ready,
    input  wire [WORD_W-1:0] i_word,
    output wire o_valid,
    input  wire i_ready_out,
    output wire [WORD_W-1:0] o_word,
    output wire [WORD_W-1:0] o_receipt,
    output reg [$clog2(ENTRIES+1)-1:0] o_count,
    output reg [$clog2(ENTRIES+1)-1:0] o_high_water,
    output reg [$clog2(ENTRIES)-1:0] o_read_ptr,
    output reg [$clog2(ENTRIES)-1:0] o_write_ptr,
    output reg [WORD_W-1:0] o_accepted,
    output wire [ENTRIES*WORD_W-1:0] o_receipt_slots
);
    localparam integer PTR_W = $clog2(ENTRIES);
    localparam integer COUNT_W = $clog2(ENTRIES+1);
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};

    reg [WORD_W-1:0] word_mem [0:ENTRIES-1];
    reg [WORD_W-1:0] receipt_mem [0:ENTRIES-1];
    reg [COUNT_W-1:0] next_count;

    // Admission owns the request until the encoder transfers its head.
    assign i_ready = (o_count < COUNT_W'(ENTRIES));
    assign o_valid = (o_count != {COUNT_W{1'b0}});
    assign o_word = word_mem[o_read_ptr];
    assign o_receipt = receipt_mem[o_read_ptr];
    wire enqueue = i_valid && i_ready;
    wire dequeue = o_valid && i_ready_out;

    // Export receipt storage for integration-level inspection.
    genvar receipt_slot;
    generate
        for (receipt_slot = 0; receipt_slot < ENTRIES; receipt_slot = receipt_slot + 1) begin: receipt_view
            assign o_receipt_slots[receipt_slot*WORD_W +: WORD_W] = receipt_mem[receipt_slot];
        end
    endgenerate

    always @(*) begin
        next_count = o_count;
        case ({enqueue, dequeue})
            2'b10: next_count = o_count + COUNT_W'(1);
            2'b01: next_count = o_count - COUNT_W'(1);
            default: begin end
        endcase
    end

    integer init_slot;
    initial begin
        o_count = {COUNT_W{1'b0}};
        o_high_water = {COUNT_W{1'b0}};
        o_read_ptr = {PTR_W{1'b0}};
        o_write_ptr = {PTR_W{1'b0}};
        o_accepted = {WORD_W{1'b0}};
        for (init_slot = 0; init_slot < ENTRIES; init_slot = init_slot + 1) begin
            word_mem[init_slot] = {WORD_W{1'b0}};
            receipt_mem[init_slot] = {WORD_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (enqueue) begin
            word_mem[o_write_ptr] <= i_word;
            receipt_mem[o_write_ptr] <= o_accepted + ONE;
            o_accepted <= o_accepted + ONE;
            if (o_write_ptr == PTR_W'(ENTRIES-1))
                o_write_ptr <= {PTR_W{1'b0}};
            else
                o_write_ptr <= o_write_ptr + PTR_W'(1);
        end

        if (dequeue) begin
            if (o_read_ptr == PTR_W'(ENTRIES-1))
                o_read_ptr <= {PTR_W{1'b0}};
            else
                o_read_ptr <= o_read_ptr + PTR_W'(1);
        end

        o_count <= next_count;
        if (next_count > o_high_water)
            o_high_water <= next_count;
    end
endmodule

module dispatch_tree_queue #(
    parameter integer WORD_W = 32,
    parameter integer DEPTH = 16,
    parameter integer BLOCKS = 4,
    parameter integer BLOCK_SIZE = 4,
    parameter integer INGRESS_DEPTH = 6
) (
    input  wire clk,
    input  wire i_valid,
    output wire i_ready,
    input  wire [WORD_W-1:0] i_word,
    output wire o_valid,
    input  wire i_out_ready,
    output wire [WORD_W-1:0] o_word,
    output wire [$clog2(BLOCKS*BLOCK_SIZE)-1:0] o_lane,
    output wire o_has_lane,
    output wire [WORD_W-1:0] o_ticket,
    output wire [$clog2(INGRESS_DEPTH+1)-1:0] o_ingress_count,
    output wire [$clog2(INGRESS_DEPTH+1)-1:0] o_ingress_high_water,
    output wire [WORD_W-1:0] o_ingress_accepted
);
    // BLOCKS and BLOCK_SIZE are powers of two, each at least two.
    // BLOCKS*BLOCK_SIZE must not exceed WORD_W; DEPTH is at least two.
    // The supplied facts specialize the four-block default configuration.
    localparam integer LANES = BLOCKS * BLOCK_SIZE;
    localparam integer LOCAL_W = $clog2(BLOCK_SIZE);
    localparam integer BLOCK_W = $clog2(BLOCKS);
    localparam integer LANE_W = LOCAL_W + BLOCK_W;
    localparam integer PTR_W = $clog2(DEPTH);
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] DEPTH_WORD = DEPTH;
    localparam [1:0] EMPTY = 2'd0;
    localparam [1:0] ARMED = 2'd1;
    localparam [1:0] STARTED = 2'd2;

    // Admission buffers a request before ARM prepares its first level.
    // START registers the second level and its admission receipt.
    // FINISH transfers the stable ingress head into the result FIFO.
    reg [1:0] phase;
    reg scope_armed;
    reg [WORD_W-1:0] arm_word;
    reg [WORD_W-1:0] arm_ticket;
    wire [LANES-1:0] arm_mask = arm_word[LANES-1:0];

    reg [BLOCKS-1:0] local_valid;
    reg [LOCAL_W-1:0] local_index [0:BLOCKS-1];
    reg [WORD_W-1:0] local_ticket [0:BLOCKS-1];
    reg start_valid;
    reg [BLOCK_W-1:0] start_block;
    reg [LOCAL_W-1:0] start_local;
    reg [WORD_W-1:0] start_ticket;
    wire [LANE_W-1:0] start_lane = {start_block, start_local};

    // FIFO entries are completed dispatch records, not unfinished work.
    reg [WORD_W-1:0] word_mem [0:DEPTH-1];
    reg [LANE_W-1:0] lane_mem [0:DEPTH-1];
    reg lane_valid_mem [0:DEPTH-1];
    reg [WORD_W-1:0] ticket_mem [0:DEPTH-1];
    reg [PTR_W-1:0] wr_ptr;
    reg [PTR_W-1:0] rd_ptr;
    reg [WORD_W-1:0] count;
    wire ingress_valid;
    wire ingress_ready;
    wire [WORD_W-1:0] ingress_word;
    wire [WORD_W-1:0] ingress_ticket;
    wire [$clog2(INGRESS_DEPTH)-1:0] ingress_rd;
    wire [$clog2(INGRESS_DEPTH)-1:0] ingress_wr;
    wire [INGRESS_DEPTH*WORD_W-1:0] ingress_receipts;

    // Burst absorption is independent of receiver stalls and encoding.
    dispatch_ingress_queue #(
        .WORD_W(WORD_W),
        .ENTRIES(INGRESS_DEPTH)
    ) ingress_queue (
        .clk(clk),
        .i_valid(i_valid),
        .i_ready(i_ready),
        .i_word(i_word),
        .o_valid(ingress_valid),
        .i_ready_out(ingress_ready),
        .o_word(ingress_word),
        .o_receipt(ingress_ticket),
        .o_count(o_ingress_count),
        .o_high_water(o_ingress_high_water),
        .o_read_ptr(ingress_rd),
        .o_write_ptr(ingress_wr),
        .o_accepted(o_ingress_accepted),
        .o_receipt_slots(ingress_receipts)
    );


    assign ingress_ready = (phase == STARTED) && (count < DEPTH_WORD)
                           && (ingress_word == arm_word);
    wire finish_event = ingress_valid && ingress_ready;
    assign o_valid = (count != {WORD_W{1'b0}});
    wire retire_event = o_valid && i_out_ready;
    wire arm_event = (phase == EMPTY) && ingress_valid && (count < DEPTH_WORD);

    assign o_word = word_mem[rd_ptr];
    assign o_lane = lane_mem[rd_ptr];
    assign o_has_lane = lane_valid_mem[rd_ptr];
    assign o_ticket = ticket_mem[rd_ptr];

    // First level: independently find the lowest requested lane per block.
    reg [BLOCKS-1:0] incoming_local_valid;
    reg [LOCAL_W-1:0] incoming_local_index [0:BLOCKS-1];
    integer g;
    integer l;
    always @(*) begin
        incoming_local_valid = {BLOCKS{1'b0}};
        for (g = 0; g < BLOCKS; g = g + 1) begin
            incoming_local_index[g] = {LOCAL_W{1'b0}};
            for (l = 0; l < BLOCK_SIZE; l = l + 1) begin
                if (!incoming_local_valid[g] && ingress_word[g*BLOCK_SIZE+l]) begin
                    incoming_local_valid[g] = 1'b1;
                    incoming_local_index[g] = LOCAL_W'(l);
                end
            end
        end
    end

    // Second level: choose the lowest nonempty block. Its local index
    // supplies the low bits of the final concatenated lane index.
    reg winning_block_valid;
    reg [BLOCK_W-1:0] winning_block;
    integer b;
    always @(*) begin
        winning_block_valid = 1'b0;
        winning_block = {BLOCK_W{1'b0}};
        for (b = 0; b < BLOCKS; b = b + 1) begin
            if (!winning_block_valid && local_valid[b]) begin
                winning_block_valid = 1'b1;
                winning_block = BLOCK_W'(b);
            end
        end
    end

    integer init_entry;
    integer init_block;
    initial begin
        phase = EMPTY;
        scope_armed = 1'b0;
        arm_word = {WORD_W{1'b0}};
        arm_ticket = {WORD_W{1'b0}};
        local_valid = {BLOCKS{1'b0}};
        start_valid = 1'b0;
        start_block = {BLOCK_W{1'b0}};
        start_local = {LOCAL_W{1'b0}};
        start_ticket = {WORD_W{1'b0}};
        wr_ptr = {PTR_W{1'b0}};
        rd_ptr = {PTR_W{1'b0}};
        count = {WORD_W{1'b0}};
        for (init_block = 0; init_block < BLOCKS; init_block = init_block + 1) begin
            local_index[init_block] = {LOCAL_W{1'b0}};
            local_ticket[init_block] = {WORD_W{1'b0}};
        end
        for (init_entry = 0; init_entry < DEPTH; init_entry = init_entry + 1) begin
            word_mem[init_entry] = {WORD_W{1'b0}};
            lane_mem[init_entry] = {LANE_W{1'b0}};
            lane_valid_mem[init_entry] = 1'b0;
            ticket_mem[init_entry] = {WORD_W{1'b0}};
        end
    end

    integer arm_block;
    always @(posedge clk) begin
        // Q is the first ARM event. Its scope latch is never cleared.
        if (arm_event) begin
            scope_armed <= 1'b1;
            phase <= ARMED;
            arm_word <= ingress_word;
            arm_ticket <= arm_ticket + ONE;
            local_valid <= incoming_local_valid;
            for (arm_block = 0; arm_block < BLOCKS; arm_block = arm_block + 1) begin
                local_index[arm_block] <= incoming_local_index[arm_block];
                local_ticket[arm_block] <= arm_ticket + ONE;
            end
        end else if (ingress_valid && (phase != EMPTY)) begin
            if (ingress_word != arm_word) begin
                // Nothing has been accepted; discard only this preparation.
                phase <= EMPTY;
            end else if ((phase == ARMED) &&
                         ((count < DEPTH_WORD) || retire_event)) begin
                phase <= STARTED;
                start_valid <= winning_block_valid;
                start_block <= winning_block;
                start_local <= local_index[winning_block];
                start_ticket <= ingress_ticket;
            end else if (finish_event) begin
                phase <= EMPTY;
            end
        end

        if (finish_event) begin
            word_mem[wr_ptr] <= ingress_word;
            lane_mem[wr_ptr] <= start_lane;
            lane_valid_mem[wr_ptr] <= start_valid;
            ticket_mem[wr_ptr] <= start_ticket;
            if (wr_ptr == PTR_W'(DEPTH-1))
                wr_ptr <= {PTR_W{1'b0}};
            else
                wr_ptr <= wr_ptr + {{(PTR_W-1){1'b0}}, 1'b1};
        end

        if (retire_event) begin
            if (rd_ptr == PTR_W'(DEPTH-1))
                rd_ptr <= {PTR_W{1'b0}};
            else
                rd_ptr <= rd_ptr + {{(PTR_W-1){1'b0}}, 1'b1};
        end

        case ({finish_event, retire_event})
            2'b10: count <= count + ONE;
            2'b01: count <= count - ONE;
            default: begin end
        endcase
    end

    // After Q, FINISH must carry the earlier ARM/START receipt for its
    // selected lane. An empty mask finishes as a record with no lane.
    always @(posedge clk)
        assert (!(scope_armed && finish_event) ||
                ((start_valid == (|arm_mask)) &&
                 (!start_valid || ((start_ticket == arm_ticket) &&
                                   arm_mask[start_lane]))));

    // Accepted requests remain in ingress storage until FINISH transfers
    // them to result storage. Encoding drains independently of new input;
    // only the receiver's handshake releases a completed record.
endmodule
