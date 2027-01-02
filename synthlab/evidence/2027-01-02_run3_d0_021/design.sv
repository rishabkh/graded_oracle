module retirement_register_file #(
    parameter integer ENTRIES = 16,
    parameter integer WORD_W = 32,
    parameter integer ADDR_W = $clog2(ENTRIES)
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_issue,
    input  wire [ADDR_W-1:0]     i_dst,
    input  wire [WORD_W-1:0]     i_result,
    input  wire [WORD_W-1:0]     i_pc,
    input  wire                  i_epoch_end,
    input  wire [ADDR_W-1:0]     i_read_addr,
    output wire                  o_read_pending,
    output wire [WORD_W-1:0]     o_read_committed,
    output wire [WORD_W-1:0]     o_read_latest,
    output wire [WORD_W-1:0]     o_read_writer_pc,
    output wire                  o_retire_valid,
    output wire [ADDR_W-1:0]     o_retire_dst,
    output wire [WORD_W-1:0]     o_retire_value,
    output wire [WORD_W-1:0]     o_retire_pc
);
    // Supported ENTRIES values are powers of two, at least two.
    // i_ce is the global clock enable. Every i_issue on an enabled
    // edge is accepted, with no ready/valid negotiation or backpressure.
    //
    // Completed instructions pass through a single-resident ROB stage.
    // Its physical slot rotates through the storage. An instruction
    // retires on the next enabled edge, independently of later issues.
    // Retirement and replacement can occur on the same edge.
    localparam [31:0] ENTRY_COUNT = ENTRIES;
    localparam [31:0] LAST_SLOT = ENTRIES - 32'd1;

    reg [WORD_W-1:0] arch_value [0:ENTRIES-1];
    reg [WORD_W-1:0] arch_writer_pc [0:ENTRIES-1];
    reg [ENTRIES-1:0] pending;

    reg [WORD_W-1:0] rob_value [0:ENTRIES-1];
    reg [WORD_W-1:0] rob_pc [0:ENTRIES-1];
    reg [ADDR_W-1:0] rob_dst [0:ENTRIES-1];
    reg [31:0] active_slot;
    reg rob_valid;

    // Earlier dispatch event and payload, independent of the ROB arrays.
    reg dispatch_valid;
    reg [ADDR_W-1:0] dispatch_dst;
    reg [WORD_W-1:0] dispatch_value;
    reg [WORD_W-1:0] dispatch_pc;

    // Preserve the earlier dispatch witness when retirement is observed.
    reg retired_observed;
    reg history_valid;
    reg [ADDR_W-1:0] history_dst;
    reg [WORD_W-1:0] history_value;
    reg [WORD_W-1:0] history_pc;
    reg before_first_epoch_end;

    wire [31:0] next_slot = (active_slot == LAST_SLOT)
                              ? 32'd0 : active_slot + 32'd1;

    integer j;
    initial begin
        for (j = 0; j < ENTRIES; j = j + 1) begin
            arch_value[j] = {WORD_W{1'b0}};
            arch_writer_pc[j] = {WORD_W{1'b0}};
            rob_value[j] = {WORD_W{1'b0}};
            rob_pc[j] = {WORD_W{1'b0}};
            rob_dst[j] = {ADDR_W{1'b0}};
        end
        pending = {ENTRIES{1'b0}};
        active_slot = 32'd0;
        rob_valid = 1'b0;
        dispatch_valid = 1'b0;
        dispatch_dst = {ADDR_W{1'b0}};
        dispatch_value = {WORD_W{1'b0}};
        dispatch_pc = {WORD_W{1'b0}};
        retired_observed = 1'b0;
        history_valid = 1'b0;
        history_dst = {ADDR_W{1'b0}};
        history_value = {WORD_W{1'b0}};
        history_pc = {WORD_W{1'b0}};
        before_first_epoch_end = 1'b1;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_epoch_end)
                before_first_epoch_end <= 1'b0;

            retired_observed <= rob_valid;
            if (rob_valid) begin
                // Only retirement writes committed architectural state.
                arch_value[rob_dst[active_slot]] <= rob_value[active_slot];
                arch_writer_pc[rob_dst[active_slot]] <= rob_pc[active_slot];
                pending[rob_dst[active_slot]] <= 1'b0;

                history_valid <= dispatch_valid;
                history_dst <= dispatch_dst;
                history_value <= dispatch_value;
                history_pc <= dispatch_pc;
            end

            rob_valid <= i_issue;
            dispatch_valid <= i_issue;
            if (i_issue) begin
                active_slot <= next_slot;
                rob_dst[next_slot] <= i_dst;
                rob_value[next_slot] <= i_result;
                rob_pc[next_slot] <= i_pc;

                dispatch_dst <= i_dst;
                dispatch_value <= i_result;
                dispatch_pc <= i_pc;

                // A simultaneous newer issue wins over retirement's clear.
                pending[i_dst] <= 1'b1;
            end
        end
    end

    assign o_read_pending = pending[i_read_addr];
    assign o_read_committed = arch_value[i_read_addr];
    assign o_read_latest = pending[i_read_addr]
                            ? rob_value[active_slot]
                            : arch_value[i_read_addr];
    assign o_read_writer_pc = pending[i_read_addr]
                               ? rob_pc[active_slot]
                               : arch_writer_pc[i_read_addr];

    // These describe the retirement performed on the current enabled edge.
    assign o_retire_valid = i_ce && rob_valid;
    assign o_retire_dst = rob_dst[active_slot];
    assign o_retire_value = rob_value[active_slot];
    assign o_retire_pc = rob_pc[active_slot];

    // Before the first epoch boundary, every observed retirement must
    // match a previously accepted dispatch, including its destination,
    // architectural value, and writer provenance.
    always @(posedge clk)
        assert (!(before_first_epoch_end && retired_observed) ||
                (history_valid &&
                 (arch_value[history_dst] == history_value) &&
                 (arch_writer_pc[history_dst] == history_pc)));
endmodule
