module diagram_label_scan_rf #(
    parameter integer DEPTH = 32'd4,
    parameter integer ADDR_W = (DEPTH <= 32'd1) ? 32'd1 : $clog2(DEPTH),
    parameter integer CFG_DEPTH = 32'd6,
    parameter integer CFG_AW = (CFG_DEPTH <= 32'd1) ? 32'd1 : $clog2(CFG_DEPTH),
    parameter integer CFG_COUNT_W = $clog2(CFG_DEPTH + 32'd2)
) (
    input  wire                  clk,
    input  wire                  i_ce,

    input  wire                  cfg_valid,
    output wire                  cfg_ready,
    input  wire [ADDR_W-1:0]     cfg_addr,
    input  wire [15:0]           cfg_word,
    input  wire [15:0]           cfg_origin,

    input  wire [ADDR_W-1:0]     read_a_addr,
    input  wire [ADDR_W-1:0]     read_b_addr,
    output wire [15:0]           read_a_data,
    output wire [15:0]           read_b_data,

    input  wire                  req_valid,
    output wire                  req_ready,
    output reg                   busy,

    output wire                  out_valid,
    input  wire                  out_ready,
    output reg  [15:0]           out_label,
    output wire [CFG_COUNT_W-1:0] cfg_pending
);
    localparam integer LOW_COUNT = DEPTH / 32'd2;
    localparam [15:0] SCAN_CYCLES = DEPTH;
    localparam [15:0] LAST_OFFSET = SCAN_CYCLES - 16'd1;

    // One addressed synchronous write port and two independent asynchronous
    // read ports. Dedicated reduction taps also read the label contributions.
    reg [15:0] label_rf [0:DEPTH-1];
    reg [15:0] partial_lo;
    reg [15:0] partial_hi;
    reg [15:0] cached_total;
    reg [15:0] origin;

    reg [15:0] cursor;
    reg [15:0] countdown;
    reg        result_pending;
    reg        past_valid;

    reg [15:0] raw_lo;
    reg [15:0] raw_hi;
    integer r;
    integer init_index;

    localparam [CFG_AW-1:0] CFG_LAST = CFG_DEPTH - 32'd1;
    reg [ADDR_W-1:0] cfg_q_addr [0:CFG_DEPTH-1];
    reg [15:0] cfg_q_word [0:CFG_DEPTH-1];
    reg [15:0] cfg_q_origin [0:CFG_DEPTH-1];
    reg [CFG_AW:0] cfg_wr_ptr, cfg_rd_ptr;
    reg [ADDR_W-1:0] cfg_commit_addr;
    reg [15:0] cfg_commit_word, cfg_commit_origin, cfg_commit_delta;
    reg cfg_commit_valid;
    reg prefer_req;
    integer cfg_init_index;

    initial begin
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            label_rf[init_index] = 16'd0;
        partial_lo    = 16'd0;
        partial_hi    = 16'd0;
        cached_total  = 16'd0;
        origin        = 16'd0;
        cursor        = 16'd0;
        countdown     = 16'd0;
        busy          = 1'b0;
        result_pending = 1'b0;
        past_valid    = 1'b0;
        out_label     = 16'd0;
        cfg_wr_ptr = {(CFG_AW+1){1'b0}};
        cfg_rd_ptr = {(CFG_AW+1){1'b0}};
        cfg_commit_addr = {ADDR_W{1'b0}};
        cfg_commit_word = 16'd0;
        cfg_commit_origin = 16'd0;
        cfg_commit_delta = 16'd0;
        cfg_commit_valid = 1'b0;
        prefer_req = 1'b0;
        for (cfg_init_index = 32'd0; cfg_init_index < CFG_DEPTH;
             cfg_init_index = cfg_init_index + 32'd1) begin
            cfg_q_addr[cfg_init_index] = {ADDR_W{1'b0}};
            cfg_q_word[cfg_init_index] = 16'd0;
            cfg_q_origin[cfg_init_index] = 16'd0;
        end
    end

    wire [CFG_AW-1:0] cfg_wr_index = cfg_wr_ptr[CFG_AW-1:0];
    wire [CFG_AW-1:0] cfg_rd_index = cfg_rd_ptr[CFG_AW-1:0];
    wire cfg_empty = (cfg_wr_ptr == cfg_rd_ptr);
    wire cfg_full = (cfg_wr_ptr[CFG_AW] != cfg_rd_ptr[CFG_AW])
                 && (cfg_wr_index == cfg_rd_index);
    wire [CFG_AW:0] cfg_used =
        (cfg_wr_ptr[CFG_AW] == cfg_rd_ptr[CFG_AW])
        ? {1'b0, cfg_wr_index} - {1'b0, cfg_rd_index}
        : CFG_DEPTH + {1'b0, cfg_wr_index} - {1'b0, cfg_rd_index};
    wire cfg_engine_idle = !busy && !cfg_commit_valid;
    wire cfg_push = cfg_valid && cfg_ready;
    wire cfg_pop = i_ce && cfg_engine_idle && !cfg_empty
                 && (!req_valid || !prefer_req || result_pending);
    wire cfg_commit = i_ce && cfg_commit_valid && !busy;
    wire req_take = req_valid && req_ready;
    wire [15:0] cfg_head_old = (cfg_rd_index < CFG_DEPTH)
                            ? label_rf[cfg_q_addr[cfg_rd_index]] : 16'd0;
    assign cfg_pending = cfg_used + cfg_commit_valid;

    always @(posedge clk) begin
        if (i_ce) begin
            if (cfg_push) begin
                cfg_q_addr[cfg_wr_index] <= cfg_addr;
                cfg_q_word[cfg_wr_index] <= cfg_word;
                cfg_q_origin[cfg_wr_index] <= cfg_origin;
                cfg_wr_ptr <= (cfg_wr_index == CFG_LAST)
                    ? {!cfg_wr_ptr[CFG_AW], {CFG_AW{1'b0}}}
                    : cfg_wr_ptr + 1'b1;
            end
            if (cfg_pop) begin
                cfg_rd_ptr <= (cfg_rd_index == CFG_LAST)
                    ? {!cfg_rd_ptr[CFG_AW], {CFG_AW{1'b0}}}
                    : cfg_rd_ptr + 1'b1;
                cfg_commit_addr <= cfg_q_addr[cfg_rd_index];
                cfg_commit_word <= cfg_q_word[cfg_rd_index];
                cfg_commit_origin <= cfg_q_origin[cfg_rd_index];
                cfg_commit_delta <= cfg_q_word[cfg_rd_index] - cfg_head_old;
                cfg_commit_valid <= 1'b1;
            end
            if (cfg_commit)
                cfg_commit_valid <= 1'b0;
            if (cfg_pop)
                prefer_req <= 1'b1;
            else if (req_take)
                prefer_req <= 1'b0;
        end
    end

    assign read_a_data = (read_a_addr < DEPTH)
                       ? label_rf[read_a_addr] : 16'd0;
    assign read_b_data = (read_b_addr < DEPTH)
                       ? label_rf[read_b_addr] : 16'd0;

    always @(*) begin
        raw_lo = 16'd0;
        raw_hi = 16'd0;
        for (r = 32'd0; r < DEPTH; r = r + 32'd1) begin
            if (r < LOW_COUNT)
                raw_lo = raw_lo + label_rf[r];
            else
                raw_hi = raw_hi + label_rf[r];
        end
    end

    wire [15:0] old_cfg_word = (cfg_addr < DEPTH)
                            ? label_rf[cfg_commit_addr] : 16'd0;
    wire [15:0] write_delta = cfg_commit_delta;
    wire [15:0] terminal_label = origin + raw_lo + raw_hi + LAST_OFFSET;
    wire deadline_zero = (countdown == 16'd0);

    // Buffer configuration independently; alternate queued writes and scans
    // when both need the engine. An unread result does not block writes.
    assign cfg_ready = i_ce && !cfg_full
                     && (cfg_addr < DEPTH);
    assign req_ready = i_ce && cfg_engine_idle && !result_pending
                     && (cfg_empty || prefer_req);

    // Transfers are qualified by i_ce on both interfaces. A finished result
    // is presented independently of out_ready and retained until consumed.
    assign out_valid = i_ce && result_pending;

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

            if (result_pending && out_ready)
                result_pending <= 1'b0;

            if (cfg_commit) begin
                label_rf[cfg_commit_addr] <= cfg_commit_word;
                origin <= cfg_commit_origin;
                cached_total <= cached_total + write_delta;
                if (cfg_commit_addr < LOW_COUNT)
                    partial_lo <= partial_lo + write_delta;
                else
                    partial_hi <= partial_hi + write_delta;
            end else if (req_valid && req_ready) begin
                // Visit DEPTH consecutive labels, starting at the cached
                // aggregate coordinate. Arithmetic is modulo 2^16.
                busy <= 1'b1;
                cursor <= origin + cached_total;
                countdown <= SCAN_CYCLES;
            end else if (busy && countdown != 16'd0) begin
                countdown <= countdown - 16'd1;
                if (cursor == terminal_label) begin
                    busy <= 1'b0;
                    result_pending <= 1'b1;
                    out_label <= cursor;
                end else begin
                    cursor <= cursor + 16'd1;
                end
            end
        end
    end

    // A request receives SCAN_CYCLES enabled scan cycles. While the same
    // request remains outstanding, its deadline-zero state cannot change.
    always @(posedge clk) begin
        if (past_valid && busy && $stable(busy))
            assert ($stable(deadline_zero));
    end

    always @(posedge clk) begin
        if (past_valid && cfg_commit)
            assert (cached_total + cfg_commit_delta
                    == raw_lo + raw_hi + cfg_commit_word - old_cfg_word);
    end
endmodule