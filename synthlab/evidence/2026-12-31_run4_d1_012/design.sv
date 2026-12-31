module scanout_work_reports #(
    parameter integer WORD_W = 16,
    parameter integer DEPTH = 7,
    parameter integer PERIOD = 4,
    parameter integer PTR_W = $clog2(DEPTH),
    parameter integer LEVEL_W = $clog2(DEPTH+1),
    parameter integer PHASE_W = $clog2(PERIOD)
) (
    input wire clk, ce,
    input wire start, visit, finish,
    input wire [WORD_W-1:0] budget, remaining,
    output wire ready, report_valid,
    output wire [WORD_W-1:0] report_issued,
    output wire [WORD_W-1:0] report_unused,
    output wire [WORD_W-1:0] report_probes,
    output reg [WORD_W-1:0] issued, unused, probes,
    output reg [PTR_W-1:0] rd, wr,
    output reg [LEVEL_W-1:0] level,
    output reg [PHASE_W-1:0] phase,
    output wire [DEPTH*WORD_W-1:0] issued_slots,
    output wire [DEPTH*WORD_W-1:0] unused_slots,
    output wire [DEPTH*WORD_W-1:0] probe_slots
);
    localparam [WORD_W-1:0] ONE = WORD_W'(16'd1);
    reg [WORD_W-1:0] issued_mem [0:DEPTH-1];
    reg [WORD_W-1:0] unused_mem [0:DEPTH-1];
    reg [WORD_W-1:0] probe_mem [0:DEPTH-1];
    wire take = ce && (phase == 0) && (level != 0);
    wire [WORD_W-1:0] rebate = remaining - ONE;
    integer k;
    assign ready = (level < DEPTH);
    assign report_valid = take;
    assign report_issued = issued_mem[rd];
    assign report_unused = unused_mem[rd];
    assign report_probes = probe_mem[rd];
    genvar s;
    generate
        for (s = 0; s < DEPTH; s = s + 1) begin : report_status
            assign issued_slots[s*WORD_W +: WORD_W] = issued_mem[s];
            assign unused_slots[s*WORD_W +: WORD_W] = unused_mem[s];
            assign probe_slots[s*WORD_W +: WORD_W] = probe_mem[s];
        end
    endgenerate
    initial begin
        issued = {WORD_W{1'b0}};
        unused = {WORD_W{1'b0}};
        probes = {WORD_W{1'b0}};
        rd = {PTR_W{1'b0}};
        wr = {PTR_W{1'b0}};
        level = {LEVEL_W{1'b0}};
        phase = {PHASE_W{1'b0}};
        for (k = 0; k < DEPTH; k = k + 1) begin
            issued_mem[k] = {WORD_W{1'b0}};
            unused_mem[k] = {WORD_W{1'b0}};
            probe_mem[k] = {WORD_W{1'b0}};
        end
    end
    // A fixed-rate telemetry port runs independently of incoming commands.
    always @(posedge clk) begin
        if (ce) begin
            phase <= (phase == PERIOD-1)
                   ? {PHASE_W{1'b0}} : phase + 1'b1;
            if (start)
                issued <= issued + budget;
            if (visit)
                probes <= probes + ONE;
            if (finish) begin
                unused <= unused + rebate;
                issued_mem[wr] <= issued;
                unused_mem[wr] <= unused + rebate;
                probe_mem[wr] <= probes + ONE;
                wr <= (wr == DEPTH-1) ? {PTR_W{1'b0}} : wr + 1'b1;
            end
            if (take)
                rd <= (rd == DEPTH-1) ? {PTR_W{1'b0}} : rd + 1'b1;
            case ({finish, take})
                2'b10: level <= level + 1'b1;
                2'b01: level <= level - 1'b1;
            endcase
        end
    end
endmodule

module scanout_page_tlb #(
    parameter integer WORD_W = 16,
    parameter integer ENTRIES = 32,
    parameter integer AUDIT_DEPTH = 7
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_frame_begin,
    input  wire                  i_frame_end,

    // Pulse-command interface: a command counts only when o_busy is low.
    input  wire                  i_request,
    input  wire                  i_program,
    output wire                  o_busy,

    input  wire [WORD_W-1:0]     i_vpn,
    input  wire [WORD_W-1:0]     i_asid,
    input  wire                  i_write,
    input  wire                  i_exec,

    input  wire [WORD_W-1:0]     i_cfg_index,
    input  wire                  i_cfg_valid,
    input  wire [WORD_W-1:0]     i_cfg_tag,
    input  wire [WORD_W-1:0]     i_cfg_asid,
    input  wire [WORD_W-1:0]     i_cfg_ppn,
    input  wire                  i_cfg_read,
    input  wire                  i_cfg_write,
    input  wire                  i_cfg_exec,

    // Unbackpressured completion strobe, sampled on enabled clocks.
    output reg                   o_valid,
    output reg                   o_is_program,
    output reg                   o_fault,
    output reg  [WORD_W-1:0]     o_ppn,
    output wire                  o_audit_valid,
    output wire [WORD_W-1:0]     o_audit_issued,
    output wire [WORD_W-1:0]     o_audit_unused,
    output wire [WORD_W-1:0]     o_audit_probes,
    output wire [$clog2(AUDIT_DEPTH+1)-1:0] o_audit_level
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(16'd1);
    localparam [WORD_W-1:0] ENTRY_COUNT = WORD_W'(ENTRIES);
    localparam [WORD_W-1:0] LAST_SLOT = ENTRY_COUNT - ONE;

    // Fully associative translations, searched one entry per enabled clock.
    reg                      tlb_valid [0:ENTRIES-1];
    reg [WORD_W-1:0]          tlb_tag   [0:ENTRIES-1];
    reg [WORD_W-1:0]          tlb_asid  [0:ENTRIES-1];
    reg [WORD_W-1:0]          tlb_ppn   [0:ENTRIES-1];
    reg                      tlb_read  [0:ENTRIES-1];
    reg                      tlb_write [0:ENTRIES-1];
    reg                      tlb_exec  [0:ENTRIES-1];

    reg                      window_active;
    reg                      pending;
    reg [WORD_W-1:0]          scan_pos;
    reg [WORD_W-1:0]          cycles_left;
    reg [WORD_W-1:0]          req_vpn;
    reg [WORD_W-1:0]          req_asid;
    reg                      req_write;
    reg                      req_exec;

    wire slot_match;
    wire slot_permitted;

    localparam integer AUDIT_PTR_W = $clog2(AUDIT_DEPTH);
    localparam integer AUDIT_LEVEL_W = $clog2(AUDIT_DEPTH+1);
    localparam integer AUDIT_PERIOD = 4;
    localparam integer AUDIT_PHASE_W = $clog2(AUDIT_PERIOD);
    wire audit_ready, audit_start, audit_visit, audit_finish;
    wire [WORD_W-1:0] audit_issued, audit_unused, audit_probes;
    wire [AUDIT_PTR_W-1:0] audit_rd, audit_wr;
    wire [AUDIT_PHASE_W-1:0] audit_phase;
    wire [AUDIT_DEPTH*WORD_W-1:0] audit_issued_slots;
    wire [AUDIT_DEPTH*WORD_W-1:0] audit_unused_slots;
    wire [AUDIT_DEPTH*WORD_W-1:0] audit_probe_slots;
    wire [AUDIT_LEVEL_W:0] audit_held;
    assign audit_held = {1'b0, o_audit_level}
                      + {{AUDIT_LEVEL_W{1'b0}}, pending};
    assign audit_start = i_ce && i_request && !o_busy && !i_program;
    assign audit_visit = i_ce && pending;
    assign audit_finish = audit_visit
                        && (slot_match || (scan_pos == LAST_SLOT));
    scanout_work_reports #(
        .WORD_W(WORD_W), .DEPTH(AUDIT_DEPTH), .PERIOD(AUDIT_PERIOD)
    ) work_reports (
        .clk(clk), .ce(i_ce),
        .start(audit_start), .visit(audit_visit), .finish(audit_finish),
        .budget(ENTRY_COUNT), .remaining(cycles_left),
        .ready(audit_ready), .report_valid(o_audit_valid),
        .report_issued(o_audit_issued), .report_unused(o_audit_unused),
        .report_probes(o_audit_probes), .issued(audit_issued),
        .unused(audit_unused), .probes(audit_probes),
        .rd(audit_rd), .wr(audit_wr), .level(o_audit_level),
        .phase(audit_phase), .issued_slots(audit_issued_slots),
        .unused_slots(audit_unused_slots), .probe_slots(audit_probe_slots)
    );

    assign slot_match = tlb_valid[scan_pos]
                     && (tlb_tag[scan_pos] == req_vpn)
                     && (tlb_asid[scan_pos] == req_asid);

    assign slot_permitted = req_exec ? tlb_exec[scan_pos]
                          : req_write ? tlb_write[scan_pos]
                          : tlb_read[scan_pos];

    // Busy also refuses disabled clocks and out-of-range programming commands.
    assign o_busy = !i_ce || pending
                 || (!i_program && !audit_ready)
                 || (i_program && (i_cfg_index >= ENTRY_COUNT));

    initial begin
        for (integer n = 32'd0; n < ENTRIES; n = n + 32'd1) begin
            tlb_valid[n] = 1'b0;
            tlb_tag[n] = ZERO;
            tlb_asid[n] = ZERO;
            tlb_ppn[n] = ZERO;
            tlb_read[n] = 1'b0;
            tlb_write[n] = 1'b0;
            tlb_exec[n] = 1'b0;
        end
        window_active = 1'b0;
        pending = 1'b0;
        scan_pos = ZERO;
        cycles_left = ZERO;
        req_vpn = ZERO;
        req_asid = ZERO;
        req_write = 1'b0;
        req_exec = 1'b0;
        o_valid = 1'b0;
        o_is_program = 1'b0;
        o_fault = 1'b0;
        o_ppn = ZERO;
    end

    // Every state register holds when i_ce is low.
    always @(posedge clk) begin
        if (i_ce) begin
            o_valid <= 1'b0;

            // Q opens the frame window; R closes it and wins simultaneous events.
            if (i_frame_end)
                window_active <= 1'b0;
            else if (i_frame_begin)
                window_active <= 1'b1;

            if (pending) begin
                // A hit completes immediately, including a permission fault.
                // Exhausting the final slot completes with a miss fault.
                if (slot_match || (scan_pos == LAST_SLOT)) begin
                    pending <= 1'b0;
                    cycles_left <= ZERO;
                    o_valid <= 1'b1;
                    o_is_program <= 1'b0;
                    o_fault <= !slot_match || !slot_permitted;
                    o_ppn <= (slot_match && slot_permitted)
                           ? tlb_ppn[scan_pos] : ZERO;
                end else begin
                    scan_pos <= scan_pos + ONE;
                    cycles_left <= cycles_left - ONE;
                end
            end else if (i_request && !o_busy) begin
                if (i_program) begin
                    tlb_valid[i_cfg_index] <= i_cfg_valid;
                    tlb_tag[i_cfg_index] <= i_cfg_tag;
                    tlb_asid[i_cfg_index] <= i_cfg_asid;
                    tlb_ppn[i_cfg_index] <= i_cfg_ppn;
                    tlb_read[i_cfg_index] <= i_cfg_read;
                    tlb_write[i_cfg_index] <= i_cfg_write;
                    tlb_exec[i_cfg_index] <= i_cfg_exec;
                    o_valid <= 1'b1;
                    o_is_program <= 1'b1;
                    o_fault <= 1'b0;
                    o_ppn <= ZERO;
                end else begin
                    req_vpn <= i_vpn;
                    req_asid <= i_asid;
                    req_write <= i_write;
                    req_exec <= i_exec;
                    scan_pos <= ZERO;
                    cycles_left <= ENTRY_COUNT;
                    pending <= 1'b1;
                end
            end
        end
    end

    // Within a frame window, no accepted translation may exhaust its
    // ENTRIES-enabled-clock response budget while still outstanding.
    always @(posedge clk)
        if (window_active && pending)
            assert (cycles_left != ZERO);

    always @(posedge clk)
        if (o_audit_valid)
            assert (o_audit_issued == (o_audit_unused + o_audit_probes));
endmodule
