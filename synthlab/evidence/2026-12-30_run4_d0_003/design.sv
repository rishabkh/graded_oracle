module ring_stop_reserved_queue #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] DEPTH = 64'd64
) (
    input  wire                  clk,

    input  wire                  ring_in_valid,
    output wire                  ring_in_ready,
    input  wire [WORD_W-1:0]     ring_in_data,
    input  wire                  ring_in_local,

    output wire                  ring_out_valid,
    input  wire                  ring_out_ready,
    output wire [WORD_W-1:0]     ring_out_data,

    input  wire                  inject_valid,
    output wire                  inject_ready,
    input  wire [WORD_W-1:0]     inject_data,

    output wire                  eject_valid,
    input  wire                  eject_ready,
    output wire [WORD_W-1:0]     eject_data,

    input  wire                  cfg_load,
    input  wire [WORD_W-1:0]     cfg_limit
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};

    reg                         slot_valid;
    reg                         slot_local;
    reg [WORD_W-1:0]            slot_data;

    reg [WORD_W-1:0]            inj_mem [0:DEPTH-1];
    reg [WORD_W-1:0]            inj_head;
    reg [WORD_W-1:0]            inj_wptr;
    reg [WORD_W-1:0]            inj_rptr;
    reg [WORD_W-1:0]            inj_count;

    reg [WORD_W-1:0]            wait_count;
    reg [WORD_W-1:0]            reserve_limit;
    reg                         reserved;

    initial begin
        slot_valid   = 1'b0;
        slot_local   = 1'b0;
        slot_data    = ZERO;
        inj_head     = ZERO;
        inj_wptr     = ZERO;
        inj_rptr     = ZERO;
        inj_count    = ZERO;
        wait_count   = ZERO;
        reserve_limit = 64'd4;
        reserved     = 1'b0;
    end

    genvar entry;
    generate
        for (entry = 0; entry < DEPTH; entry = entry + 1) begin : initialize_queue
            initial inj_mem[entry] = ZERO;
        end
    endgenerate

    wire [WORD_W-1:0] next_wptr =
        (inj_wptr == DEPTH - ONE) ? ZERO : inj_wptr + ONE;
    wire [WORD_W-1:0] next_rptr =
        (inj_rptr == DEPTH - ONE) ? ZERO : inj_rptr + ONE;

    // A resident transit flit has priority unless a slot was reserved.
    // Local flits leave through the independent ejection interface.
    wire through_offer = slot_valid && !slot_local && !reserved;
    wire injection_offer = (inj_count != ZERO) &&
                           (reserved || !slot_valid || slot_local);

    assign ring_out_valid = through_offer || injection_offer;
    assign ring_out_data = injection_offer ? inj_head : slot_data;
    assign eject_valid = slot_valid && slot_local;
    assign eject_data = slot_data;

    wire through_pop = through_offer && ring_out_ready;
    wire injection_pop = injection_offer && ring_out_ready;
    wire local_pop = eject_valid && eject_ready;
    wire slot_pop = through_pop || local_pop;

    // Do not let a newly arriving transit flit replace an injection
    // that has already been offered to a stalled receiver.
    assign ring_in_ready = (!slot_valid || slot_pop) &&
                           !(injection_offer && !ring_out_ready);
    wire slot_push = ring_in_valid && ring_in_ready;

    // A full queue can accept a replacement on a simultaneous dequeue.
    assign inject_ready = (inj_count < DEPTH) || injection_pop;
    wire injection_push = inject_valid && inject_ready;

    always @(posedge clk) begin
        if (cfg_load)
            reserve_limit <= cfg_limit;

        if (slot_push) begin
            slot_valid <= 1'b1;
            slot_local <= ring_in_local;
            slot_data <= ring_in_data;
        end else if (slot_pop) begin
            slot_valid <= 1'b0;
        end

        if (injection_push) begin
            inj_mem[inj_wptr] <= inject_data;
            inj_wptr <= next_wptr;
        end

        if (injection_pop)
            inj_rptr <= next_rptr;

        case ({injection_push, injection_pop})
            2'b10: inj_count <= inj_count + ONE;
            2'b01: inj_count <= inj_count - ONE;
            default: begin end
        endcase

        // Cached queue head: advancing it never requires another input.
        if (injection_pop) begin
            if (inj_count > ONE)
                inj_head <= inj_mem[next_rptr];
            else if (injection_push)
                inj_head <= inject_data;
        end else if (injection_push && inj_count == ZERO) begin
            inj_head <= inject_data;
        end

        // Count successful transit grants that bypass a waiting injector.
        // Reservation changes only at a completed transfer boundary.
        if (injection_pop) begin
            wait_count <= ZERO;
            reserved <= 1'b0;
        end else if (through_pop && inj_count != ZERO) begin
            if (wait_count >= reserve_limit) begin
                reserved <= 1'b1;
            end else begin
                wait_count <= wait_count + ONE;
                if (wait_count == reserve_limit - ONE)
                    reserved <= 1'b1;
            end
        end
    end

    // With input valids, output readies, and cfg_load all low,
    // every state register and every queue entry holds its value.
    assert property ((inj_count != ZERO) || (inj_wptr == inj_rptr));
endmodule