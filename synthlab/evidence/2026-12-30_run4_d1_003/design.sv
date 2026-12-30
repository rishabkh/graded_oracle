module ring_injection_admission #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] MAIN_DEPTH = 64'd64,
    parameter integer STAGING_DEPTH = 8
) (
    input  wire clk,
    input  wire in_valid,
    output wire in_ready,
    input  wire [WORD_W-1:0] in_data,
    input  wire [WORD_W-1:0] main_count,
    input  wire retire,
    output wire issue_fire,
    output wire [WORD_W-1:0] issue_data,
    output reg [$clog2(STAGING_DEPTH+1)-1:0] staged,
    output reg [$clog2(MAIN_DEPTH+1)-1:0] credits
);
    localparam integer PTR_W = $clog2(STAGING_DEPTH);
    localparam integer CREDIT_W = $clog2(MAIN_DEPTH+1);
    localparam [PTR_W-1:0] LAST_SLOT = STAGING_DEPTH - 1;
    localparam [CREDIT_W-1:0] ADMISSION_BUDGET = MAIN_DEPTH;
    reg [WORD_W-1:0] data_mem [0:STAGING_DEPTH-1];
    reg [PTR_W-1:0] rdptr;
    reg [PTR_W-1:0] wrptr;
    reg [PTR_W-1:0] gather_age;
    reg draining;

    initial begin
        rdptr = {PTR_W{1'b0}};
        wrptr = {PTR_W{1'b0}};
        gather_age = {PTR_W{1'b0}};
        draining = 1'b0;
        staged = 0;
        credits = ADMISSION_BUDGET;
    end
    genvar staging_entry;
    generate
        for (staging_entry = 0; staging_entry < STAGING_DEPTH; staging_entry = staging_entry + 1) begin : initialize_staging
            initial data_mem[staging_entry] = {WORD_W{1'b0}};
        end
    endgenerate

    wire batch_open = draining || (staged == STAGING_DEPTH) ||
                      (gather_age == LAST_SLOT);
    wire ram_ready = (main_count < MAIN_DEPTH) || retire;
    assign issue_fire = (staged != 0) && batch_open && ram_ready;
    assign issue_data = data_mem[rdptr];
    assign in_ready = ((credits != 0) || retire) &&
                      ((staged < STAGING_DEPTH) || issue_fire);
    wire accept = in_valid && in_ready;
    wire [PTR_W-1:0] next_rdptr =
        (rdptr == LAST_SLOT) ? {PTR_W{1'b0}} : rdptr + 1'b1;
    wire [PTR_W-1:0] next_wrptr =
        (wrptr == LAST_SLOT) ? {PTR_W{1'b0}} : wrptr + 1'b1;

    always @(posedge clk) begin
        if (accept) begin
            data_mem[wrptr] <= in_data;
            wrptr <= next_wrptr;
        end
        if (issue_fire)
            rdptr <= next_rdptr;
        case ({accept, issue_fire})
            2'b10: staged <= staged + 1'b1;
            2'b01: staged <= staged - 1'b1;
            default: begin end
        endcase
        case ({accept, retire})
            2'b10: credits <= credits - 1'b1;
            2'b01: credits <= credits + 1'b1;
            default: begin end
        endcase

        if (staged == 0) begin
            gather_age <= {PTR_W{1'b0}};
            draining <= 1'b0;
        end else if (!draining) begin
            if ((staged == STAGING_DEPTH) || (gather_age == LAST_SLOT))
                draining <= 1'b1;
            else
                gather_age <= gather_age + 1'b1;
        end else if (issue_fire && staged == 1 && !accept) begin
            draining <= 1'b0;
        end
    end
endmodule

module ring_stop_reserved_queue #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] DEPTH = 64'd64,
    parameter integer STAGING_DEPTH = 8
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
    input  wire [WORD_W-1:0]     cfg_limit,
    output wire [$clog2(STAGING_DEPTH+1)-1:0] inject_staged,
    output wire [$clog2(DEPTH+1)-1:0] inject_credits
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

    // Gather injection bursts without increasing the outstanding-work budget.
    wire injection_push;
    wire [WORD_W-1:0] staged_data;
    ring_injection_admission #(
        .WORD_W(WORD_W),
        .MAIN_DEPTH(DEPTH),
        .STAGING_DEPTH(STAGING_DEPTH)
    ) admission (
        .clk(clk),
        .in_valid(inject_valid),
        .in_ready(inject_ready),
        .in_data(inject_data),
        .main_count(inj_count),
        .retire(injection_pop),
        .issue_fire(injection_push),
        .issue_data(staged_data),
        .staged(inject_staged),
        .credits(inject_credits)
    );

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
            inj_mem[inj_wptr] <= staged_data;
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
                inj_head <= staged_data;
        end else if (injection_push && inj_count == ZERO) begin
            inj_head <= staged_data;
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

    // Staged words already own space in the injection RAM.
    always @(*) begin
        assert ((inject_staged == 0) || (inj_count < DEPTH));
    end

    // Empty RAM queues retain coincident pointers after staged transfers.
    assert property ((inj_count != ZERO) || (inj_wptr == inj_rptr));
endmodule