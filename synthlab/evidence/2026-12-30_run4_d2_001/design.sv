module ring_configuration_fences #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] MAIN_DEPTH = 64'd64,
    parameter integer STAGING_DEPTH = 8,
    parameter integer ENTRIES = 6
) (
    input wire clk,
    input wire command_valid,
    output wire command_ready,
    input wire [WORD_W-1:0] command_value,
    input wire [WORD_W-1:0] main_count,
    input wire [$clog2(STAGING_DEPTH+1)-1:0] staged_count,
    input wire admission_fire,
    input wire staging_issue,
    input wire retire,
    output wire commit_valid,
    output wire [WORD_W-1:0] commit_value,
    output reg [$clog2(ENTRIES+1)-1:0] pending,
    output reg [$clog2(ENTRIES)-1:0] rdptr,
    output reg [$clog2(ENTRIES)-1:0] wrptr,
    output reg [ENTRIES-1:0] live,
    output wire [ENTRIES*$clog2(MAIN_DEPTH+1)-1:0] ram_work,
    output wire [ENTRIES*$clog2(STAGING_DEPTH+1)-1:0] stage_work,
    output wire [$clog2(MAIN_DEPTH+1):0] oldest_work,
    output wire waiting_launch,
    output wire waiting_retire
);
    localparam integer PTR_W = $clog2(ENTRIES);
    localparam integer MAIN_W = $clog2(MAIN_DEPTH+1);
    localparam integer STAGE_W = $clog2(STAGING_DEPTH+1);
    localparam [PTR_W-1:0] LAST_ENTRY = ENTRIES - 1;

    reg [WORD_W-1:0] value_mem [0:ENTRIES-1];
    reg [MAIN_W-1:0] resident_left [0:ENTRIES-1];
    reg [STAGE_W-1:0] staging_left [0:ENTRIES-1];
    integer work_entry;

    wire [MAIN_W:0] resident_snapshot =
        {1'b0, main_count[MAIN_W-1:0]} + staging_issue - retire;
    wire [STAGE_W:0] staging_snapshot =
        {1'b0, staged_count} + admission_fire - staging_issue;

    wire [PTR_W-1:0] next_rdptr =
        (rdptr == LAST_ENTRY) ? {PTR_W{1'b0}} : rdptr + 1'b1;
    wire [PTR_W-1:0] next_wrptr =
        (wrptr == LAST_ENTRY) ? {PTR_W{1'b0}} : wrptr + 1'b1;

    assign oldest_work = {1'b0, resident_left[rdptr]} +
                         staging_left[rdptr];
    assign commit_valid = (pending != 0) && (oldest_work == 0);
    assign commit_value = value_mem[rdptr];
    assign command_ready = (pending < ENTRIES) || commit_valid;
    wire command_take = command_valid && command_ready;

    assign waiting_launch = (pending != 0) &&
                            (staging_left[rdptr] != 0);
    assign waiting_retire = (pending != 0) &&
                            (resident_left[rdptr] != 0);

    initial begin
        rdptr = {PTR_W{1'b0}};
        wrptr = {PTR_W{1'b0}};
        pending = 0;
        live = {ENTRIES{1'b0}};
    end

    genvar fence_entry;
    generate
        for (fence_entry = 0; fence_entry < ENTRIES; fence_entry = fence_entry + 1) begin : initialize_fences
            initial begin
                value_mem[fence_entry] = {WORD_W{1'b0}};
                resident_left[fence_entry] = 0;
                staging_left[fence_entry] = 0;
            end
            assign ram_work[fence_entry*MAIN_W +: MAIN_W] =
                resident_left[fence_entry];
            assign stage_work[fence_entry*STAGE_W +: STAGE_W] =
                staging_left[fence_entry];
        end
    endgenerate

    always @(posedge clk) begin
        if (command_take)
            wrptr <= next_wrptr;
        if (commit_valid)
            rdptr <= next_rdptr;
    end

    always @(posedge clk) begin
        case ({command_take, commit_valid})
            2'b10: pending <= pending + 1'b1;
            2'b01: pending <= pending - 1'b1;
            default: begin end
        endcase
    end

    always @(posedge clk) begin
        if (commit_valid)
            live[rdptr] <= 1'b0;
        if (command_take)
            live[wrptr] <= 1'b1;
    end

    always @(posedge clk) begin
        for (work_entry = 0; work_entry < ENTRIES; work_entry = work_entry + 1) begin
            if (live[work_entry]) begin
                if (staging_issue && staging_left[work_entry] != 0)
                    staging_left[work_entry] <= staging_left[work_entry] - 1'b1;
                case ({staging_issue && (staging_left[work_entry] != 0),
                       retire && (resident_left[work_entry] != 0)})
                    2'b10: resident_left[work_entry] <= resident_left[work_entry] + 1'b1;
                    2'b01: resident_left[work_entry] <= resident_left[work_entry] - 1'b1;
                    default: begin end
                endcase
            end
            if (command_take && wrptr == work_entry) begin
                resident_left[work_entry] <= resident_snapshot[MAIN_W-1:0];
                staging_left[work_entry] <= staging_snapshot[STAGE_W-1:0];
            end
        end
    end

    always @(posedge clk) begin
        if (command_take)
            value_mem[wrptr] <= command_value;
    end
endmodule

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
    parameter integer STAGING_DEPTH = 8,
    parameter integer CFG_ENTRIES = 6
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
    output wire [$clog2(DEPTH+1)-1:0] inject_credits,
    output wire cfg_ready,
    output wire [$clog2(CFG_ENTRIES+1)-1:0] cfg_pending,
    output wire cfg_launch_wait,
    output wire cfg_retire_wait,
    output wire cfg_applied,
    output wire [$clog2(DEPTH+1):0] cfg_oldest_work
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam integer CFG_PTR_W = $clog2(CFG_ENTRIES);
    localparam integer CFG_MAIN_W = $clog2(DEPTH+1);
    localparam integer CFG_STAGE_W = $clog2(STAGING_DEPTH+1);
    wire [CFG_PTR_W-1:0] cfg_rdptr;
    wire [CFG_PTR_W-1:0] cfg_wrptr;
    wire [CFG_ENTRIES-1:0] cfg_live;
    wire [CFG_ENTRIES*CFG_MAIN_W-1:0] cfg_ram_work;
    wire [CFG_ENTRIES*CFG_STAGE_W-1:0] cfg_stage_work;
    wire [WORD_W-1:0] cfg_commit_data;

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

    ring_configuration_fences #(
        .WORD_W(WORD_W),
        .MAIN_DEPTH(DEPTH),
        .STAGING_DEPTH(STAGING_DEPTH),
        .ENTRIES(CFG_ENTRIES)
    ) configuration_fences (
        .clk(clk),
        .command_valid(cfg_load),
        .command_ready(cfg_ready),
        .command_value(cfg_limit),
        .main_count(inj_count),
        .staged_count(inject_staged),
        .admission_fire(inject_valid && inject_ready),
        .staging_issue(injection_push),
        .retire(injection_pop),
        .commit_valid(cfg_applied),
        .commit_value(cfg_commit_data),
        .pending(cfg_pending),
        .rdptr(cfg_rdptr),
        .wrptr(cfg_wrptr),
        .live(cfg_live),
        .ram_work(cfg_ram_work),
        .stage_work(cfg_stage_work),
        .oldest_work(cfg_oldest_work),
        .waiting_launch(cfg_launch_wait),
        .waiting_retire(cfg_retire_wait)
    );

    always @(*) begin
        assert ((cfg_pending == 0) || (cfg_oldest_work == 0) ||
                ((inj_count + inject_staged) != ZERO));
    end

    always @(posedge clk) begin
        if (cfg_applied)
            reserve_limit <= cfg_commit_data;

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