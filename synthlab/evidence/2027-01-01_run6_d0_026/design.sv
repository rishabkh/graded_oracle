module replicated_benchmark_sequencer #(
    parameter integer DEPTH = 128,
    parameter integer WORD_W = 128,
    parameter integer ADDR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  job_valid,
    output wire                  job_ready,
    input  wire [WORD_W-1:0]     job_word,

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

    assign job_ready = i_ce && (phase == PH_IDLE) &&
                       !pending_count && !entry_valid[alloc_ptr];
    assign accept_job = job_valid && job_ready;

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
            case (phase)
                PH_IDLE: begin
                    if (accept_job) begin
                        replica0[alloc_ptr] <= job_word;
                        replica1[alloc_ptr] <= job_word;
                        replica2[alloc_ptr] <= job_word;
                        replica3[alloc_ptr] <= job_word;
                        entry_valid[alloc_ptr] <= 1'b1;
                        active_slot <= alloc_ptr;
                        if (alloc_ptr == LAST_SLOT)
                            alloc_ptr <= {ADDR_W{1'b0}};
                        else
                            alloc_ptr <= alloc_ptr + {{(ADDR_W-1){1'b0}}, 1'b1};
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