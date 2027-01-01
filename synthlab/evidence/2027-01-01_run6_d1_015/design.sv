module sequencer_pending_queue #(
    parameter integer DEPTH = 5,
    parameter integer WORD_W = 128,
    parameter integer SLOT_W = 7,
    parameter integer PTR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1,
    parameter integer COUNT_W = $clog2(DEPTH + 1)
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [WORD_W-1:0]    in_word,
    input  wire [SLOT_W-1:0]    in_slot,
    output wire                 out_valid,
    input  wire                 out_ready,
    output wire [WORD_W-1:0]    out_word,
    output wire [SLOT_W-1:0]    out_slot,
    output reg  [PTR_W-1:0]     rd_ptr,
    output reg  [PTR_W-1:0]     wr_ptr,
    output reg  [COUNT_W-1:0]   used
);
    localparam [PTR_W-1:0] LAST_ENTRY = PTR_W'(DEPTH - 1);
    localparam [COUNT_W-1:0] CAPACITY = COUNT_W'(DEPTH);
    reg [WORD_W-1:0] words [0:DEPTH-1];
    reg [SLOT_W-1:0] slots [0:DEPTH-1];
    wire push;
    wire pop;
    wire full;
    wire empty;
    assign full = (used == CAPACITY);
    assign empty = (used == {COUNT_W{1'b0}});
    assign out_valid = !empty;
    assign out_word = words[rd_ptr];
    assign out_slot = slots[rd_ptr];
    assign pop = i_ce && out_valid && out_ready;
    assign in_ready = i_ce && (!full || pop);
    assign push = in_valid && in_ready;

    integer init_slot;
    initial begin
        rd_ptr = {PTR_W{1'b0}};
        wr_ptr = {PTR_W{1'b0}};
        used = {COUNT_W{1'b0}};
        for (init_slot = 0; init_slot < DEPTH; init_slot = init_slot + 1) begin
            words[init_slot] = {WORD_W{1'b0}};
            slots[init_slot] = {SLOT_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (push) begin
                words[wr_ptr] <= in_word;
                slots[wr_ptr] <= in_slot;
                if (wr_ptr == LAST_ENTRY)
                    wr_ptr <= {PTR_W{1'b0}};
                else
                    wr_ptr <= wr_ptr + {{(PTR_W-1){1'b0}}, 1'b1};
            end
            if (pop) begin
                if (rd_ptr == LAST_ENTRY)
                    rd_ptr <= {PTR_W{1'b0}};
                else
                    rd_ptr <= rd_ptr + {{(PTR_W-1){1'b0}}, 1'b1};
            end
            case ({push, pop})
                2'b10: used <= used + {{(COUNT_W-1){1'b0}}, 1'b1};
                2'b01: used <= used - {{(COUNT_W-1){1'b0}}, 1'b1};
                default: used <= used;
            endcase
        end
    end
endmodule

module replicated_benchmark_sequencer #(
    parameter integer DEPTH = 128,
    parameter integer WORD_W = 128,
    parameter integer ADDR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1,
    parameter integer QUEUE_DEPTH = 5,
    parameter integer QUEUE_PTR_W = (QUEUE_DEPTH > 1) ? $clog2(QUEUE_DEPTH) : 1,
    parameter integer QUEUE_COUNT_W = $clog2(QUEUE_DEPTH + 1)
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  job_valid,
    output wire                  job_ready,
    input  wire [WORD_W-1:0]     job_word,
    output wire [ADDR_W-1:0]     job_slot,
    output wire [QUEUE_COUNT_W-1:0] queued_jobs,

    output wire                  arm_event,
    output wire [WORD_W-1:0]     arm_word,
    output wire                  start_event,
    output wire [WORD_W-1:0]     start_word,
    output wire                  finish_valid,
    input  wire                  finish_ready,
    output wire [WORD_W-1:0]     finish_word,

    input  wire [ADDR_W-1:0]     probe_addr,
    output wire                  probe_valid,
    output wire [WORD_W-1:0]     probe_word
);
    localparam [1:0] PH_IDLE   = 2'b00;
    localparam [1:0] PH_ARM    = 2'b01;
    localparam [1:0] PH_START  = 2'b10;
    localparam [1:0] PH_FINISH = 2'b11;
    localparam [ADDR_W-1:0] LAST_SLOT = ADDR_W'(DEPTH - 1);

    // Four physical copies provide independent observation ports.
    // Every accepted descriptor is broadcast to every copy.
    (* keep = 1, ram_style = "block" *)
    reg [WORD_W-1:0] replica0 [0:DEPTH-1];
    (* keep = 1, ram_style = "block" *)
    reg [WORD_W-1:0] replica1 [0:DEPTH-1];
    (* keep = 1, ram_style = "block" *)
    reg [WORD_W-1:0] replica2 [0:DEPTH-1];
    (* keep = 1, ram_style = "block" *)
    reg [WORD_W-1:0] replica3 [0:DEPTH-1];

    reg [DEPTH-1:0] entry_valid;
    reg [ADDR_W-1:0] alloc_ptr;
    reg [ADDR_W-1:0] active_slot;
    reg [1:0] phase;

    // Benchmark execution is serialized: at most one descriptor is live.
    // Storage slots rotate rather than overwriting the live descriptor.
    reg pending_count;
    reg scope_window;
    reg seen_arm;
    reg seen_start;
    reg [WORD_W-1:0] arm_ticket;
    reg [WORD_W-1:0] start_ticket;

    wire accept_job;
    wire retire_job;
    wire enqueue_job;
    wire queue_valid;
    wire [WORD_W-1:0] queue_word;
    wire [ADDR_W-1:0] queue_slot;
    wire [QUEUE_PTR_W-1:0] queue_rd_ptr;
    wire [QUEUE_PTR_W-1:0] queue_wr_ptr;
    wire [QUEUE_COUNT_W-1:0] queue_count;

    sequencer_pending_queue #(
        .DEPTH(QUEUE_DEPTH), .WORD_W(WORD_W), .SLOT_W(ADDR_W),
        .PTR_W(QUEUE_PTR_W), .COUNT_W(QUEUE_COUNT_W)
    ) pending_queue (
        .clk(clk), .i_ce(i_ce),
        .in_valid(job_valid), .in_ready(job_ready),
        .in_word(job_word), .in_slot(alloc_ptr),
        .out_valid(queue_valid), .out_ready(retire_job),
        .out_word(queue_word), .out_slot(queue_slot),
        .rd_ptr(queue_rd_ptr), .wr_ptr(queue_wr_ptr),
        .used(queue_count)
    );

    assign job_slot = alloc_ptr;
    assign queued_jobs = queue_count;
    assign enqueue_job = job_valid && job_ready;
    assign accept_job = i_ce && (phase == PH_IDLE) && !pending_count &&
                        queue_valid && (queue_slot <= LAST_SLOT) &&
                        !entry_valid[queue_slot];

    assign arm_word = replica0[active_slot];
    assign start_word = replica2[active_slot];
    assign finish_word = replica3[active_slot];

    assign arm_event = i_ce && (phase == PH_ARM) &&
                       pending_count && entry_valid[active_slot];
    assign start_event = i_ce && (phase == PH_START) &&
                         pending_count && entry_valid[active_slot];
    assign finish_valid = i_ce && (phase == PH_FINISH) &&
                          pending_count && entry_valid[active_slot];
    assign retire_job = finish_valid && finish_ready;

    // Replica 1 serves an independently addressed, combinational probe port.
    assign probe_valid = (probe_addr <= LAST_SLOT) && entry_valid[probe_addr];
    assign probe_word = probe_valid ? replica1[probe_addr] : {WORD_W{1'b0}};

    integer init_slot;
    initial begin
        entry_valid = {DEPTH{1'b0}};
        alloc_ptr = {ADDR_W{1'b0}};
        active_slot = {ADDR_W{1'b0}};
        phase = PH_IDLE;
        pending_count = 1'b0;
        scope_window = 1'b0;
        seen_arm = 1'b0;
        seen_start = 1'b0;
        arm_ticket = {WORD_W{1'b0}};
        start_ticket = {WORD_W{1'b0}};
        for (init_slot = 0; init_slot < DEPTH; init_slot = init_slot + 1) begin
            replica0[init_slot] = {WORD_W{1'b0}};
            replica1[init_slot] = {WORD_W{1'b0}};
            replica2[init_slot] = {WORD_W{1'b0}};
            replica3[init_slot] = {WORD_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (enqueue_job) begin
                if (alloc_ptr == LAST_SLOT)
                    alloc_ptr <= {ADDR_W{1'b0}};
                else
                    alloc_ptr <= alloc_ptr + {{(ADDR_W-1){1'b0}}, 1'b1};
            end
            case (phase)
                PH_IDLE: begin
                    if (accept_job) begin
                        replica0[queue_slot] <= queue_word;
                        replica1[queue_slot] <= queue_word;
                        entry_valid[queue_slot] <= 1'b1;
                        active_slot <= queue_slot;
                        pending_count <= 1'b1;
                        phase <= PH_ARM;
                        // Q: opening a fresh execution window.
                        scope_window <= 1'b1;
                        seen_arm <= 1'b0;
                        seen_start <= 1'b0;
                        arm_ticket <= {WORD_W{1'b0}};
                        start_ticket <= {WORD_W{1'b0}};
                    end
                end
                PH_ARM: begin
                    if (arm_event) begin
                        replica2[queue_slot] <= queue_word;
                        replica3[queue_slot] <= queue_word;
                        seen_arm <= 1'b1;
                        arm_ticket <= arm_word;
                    end
                    phase <= PH_START;
                end
                PH_START: begin
                    if (start_event) begin
                        seen_start <= 1'b1;
                        start_ticket <= start_word;
                    end
                    phase <= PH_FINISH;
                end
                PH_FINISH: begin
                    // The result appears without waiting for finish_ready.
                    // Its descriptor remains live until it is consumed.
                    if (retire_job) begin
                        entry_valid[active_slot] <= 1'b0;
                        pending_count <= 1'b0;
                        phase <= PH_IDLE;
                        // R: closing this execution window.
                        scope_window <= 1'b0;
                    end
                end
            endcase
        end
    end

    // Within each window, START requires a matching earlier ARM;
    // FINISH requires matching earlier ARM and START observations.
    assert property (
        !scope_window ||
        ((!start_event ||
          (seen_arm && arm_ticket == start_word)) &&
         (!finish_valid ||
          (seen_arm && seen_start &&
           arm_ticket == finish_word && start_ticket == finish_word)))
    );
endmodule