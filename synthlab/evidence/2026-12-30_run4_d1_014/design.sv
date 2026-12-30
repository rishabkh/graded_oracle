module inhibit_issue_deadline #(
    parameter integer WORD_W = 16,
    parameter [WORD_W-1:0] SERVICE_CYCLES = 16'd8,
    parameter integer ISSUE_DEPTH = 7
) (
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire                  cfg_valid,
    output wire                  cfg_ready,
    input  wire [WORD_W-1:0]     cfg_requested_mask,
    input  wire [WORD_W-1:0]     cfg_inhibit_mask,
    input  wire                  cfg_debug_entry,

    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_data,

    output reg                   out_valid,
    input  wire                  out_ready,
    output reg  [WORD_W-1:0]     out_data,
    output wire [$clog2(ISSUE_DEPTH):0] queued_count
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] DEADLINE =
        (SERVICE_CYCLES == ZERO) ? ONE : SERVICE_CYCLES;
    localparam integer ISSUE_AW = $clog2(ISSUE_DEPTH);

    reg [WORD_W-1:0] requested_mask;
    reg [WORD_W-1:0] inhibit_mask;
    reg [WORD_W-1:0] allowed_mask;
    reg [WORD_W-1:0] countdown;
    reg pending;
    reg before_debug;
    reg [WORD_W-1:0] issue_mem [0:ISSUE_DEPTH-1];
    reg [ISSUE_AW:0] issue_rd_ptr;
    reg [ISSUE_AW:0] issue_wr_ptr;
    reg issue_stage_valid;
    reg [WORD_W-1:0] issue_stage_data;
    reg cfg_yield;
    integer issue_i;

    // Inhibit gates: each veto bit suppresses its requested issue lane.
    wire [WORD_W-1:0] cfg_allowed =
        cfg_requested_mask & ~cfg_inhibit_mask;
    wire [WORD_W-1:0] live_allowed =
        requested_mask & ~inhibit_mask;

    wire [ISSUE_AW-1:0] issue_rd_index =
        issue_rd_ptr[ISSUE_AW-1:0];
    wire [ISSUE_AW-1:0] issue_wr_index =
        issue_wr_ptr[ISSUE_AW-1:0];
    wire issue_empty = (issue_rd_ptr == issue_wr_ptr);
    wire issue_full = (issue_rd_index == issue_wr_index) &&
                      (issue_rd_ptr[ISSUE_AW] != issue_wr_ptr[ISSUE_AW]);
    wire issue_idle = !pending && !out_valid;
    wire issue_drained = issue_empty && !issue_stage_valid && issue_idle;
    wire cfg_turn = !cfg_yield || !in_valid ||
                    (live_allowed == ZERO);
    assign queued_count =
        (issue_rd_ptr[ISSUE_AW] == issue_wr_ptr[ISSUE_AW]) ?
        ({1'b0, issue_wr_index} - {1'b0, issue_rd_index}) :
        (ISSUE_DEPTH + {1'b0, issue_wr_index} -
                       {1'b0, issue_rd_index});

    // Drain the current mask epoch before committing another configuration.
    assign cfg_ready = issue_drained && cfg_turn;
    assign in_ready = !issue_full && (live_allowed != ZERO) &&
                      (!cfg_valid || (issue_drained && !cfg_turn));

    wire cfg_take = cfg_valid && cfg_ready;
    wire in_take = in_valid && in_ready;
    wire issue_take = issue_idle && issue_stage_valid;
    wire issue_fetch = !issue_empty &&
                       (!issue_stage_valid || issue_take);

    initial begin
        issue_rd_ptr = {(ISSUE_AW+1){1'b0}};
        issue_wr_ptr = {(ISSUE_AW+1){1'b0}};
        issue_stage_valid = 1'b0;
        issue_stage_data = ZERO;
        cfg_yield = 1'b0;
        for (issue_i = 0; issue_i < ISSUE_DEPTH; issue_i = issue_i + 1)
            issue_mem[issue_i] = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_rd_ptr <= {(ISSUE_AW+1){1'b0}};
            issue_wr_ptr <= {(ISSUE_AW+1){1'b0}};
            issue_stage_valid <= 1'b0;
            issue_stage_data <= ZERO;
            cfg_yield <= 1'b0;
            for (issue_i = 0; issue_i < ISSUE_DEPTH; issue_i = issue_i + 1)
                issue_mem[issue_i] <= ZERO;
        end else begin
            if (cfg_take)
                cfg_yield <= 1'b1;
            else if (in_take)
                cfg_yield <= 1'b0;
            if (issue_take)
                issue_stage_valid <= 1'b0;
            if (in_take) begin
                issue_mem[issue_wr_index] <= in_data & allowed_mask;
                if (issue_wr_index == ISSUE_DEPTH-1) begin
                    issue_wr_ptr <= {~issue_wr_ptr[ISSUE_AW], {ISSUE_AW{1'b0}}};
                end else begin
                    issue_wr_ptr <= issue_wr_ptr + 1'b1;
                end
            end
            if (issue_fetch) begin
                issue_stage_data <= issue_mem[issue_rd_index];
                issue_stage_valid <= 1'b1;
                if (issue_rd_index == ISSUE_DEPTH-1) begin
                    issue_rd_ptr <= {~issue_rd_ptr[ISSUE_AW], {ISSUE_AW{1'b0}}};
                end else begin
                    issue_rd_ptr <= issue_rd_ptr + 1'b1;
                end
            end
        end
    end

    initial begin
        requested_mask = ONE;
        inhibit_mask = ZERO;
        allowed_mask = ONE;
        countdown = ZERO;
        pending = 1'b0;
        out_valid = 1'b0;
        out_data = ZERO;
        before_debug = 1'b1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            requested_mask <= ONE;
            inhibit_mask <= ZERO;
            allowed_mask <= ONE;
            countdown <= ZERO;
            pending <= 1'b0;
            out_valid <= 1'b0;
            out_data <= ZERO;
            before_debug <= 1'b1;
        end else begin
            if (cfg_take) begin
                requested_mask <= cfg_requested_mask;
                inhibit_mask <= cfg_inhibit_mask;
                allowed_mask <= cfg_allowed;
                // The first accepted debug-entry configuration ends scope.
                if (cfg_debug_entry)
                    before_debug <= 1'b0;
            end

            if (out_valid && out_ready)
                out_valid <= 1'b0;

            if (issue_take) begin
                out_data <= issue_stage_data;
                pending <= 1'b1;
                countdown <= (allowed_mask != ZERO) ? DEADLINE : ZERO;
            end else if (pending) begin
                // Execution advances without further requests or output ready.
                if (countdown > ONE) begin
                    countdown <= countdown - ONE;
                end else begin
                    countdown <= ZERO;
                    pending <= 1'b0;
                    out_valid <= 1'b1;
                end
            end
            // Once valid, the result remains unchanged until transferred.
            // The execution slot otherwise retains its state.
        end
    end

    // Before debug entry, execution must finish before its budget expires.
    always @(posedge clk)
        assert (!before_debug || !pending || (countdown != ZERO));

    always @(posedge clk)
        assert (!issue_take ||
                ((issue_stage_data & inhibit_mask) == ZERO));
endmodule