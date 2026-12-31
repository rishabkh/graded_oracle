module prefetch_bank_survey #(
    parameter integer DEPTH = 96, BANKS = 8,
    parameter integer INDEX_W = $clog2(BANKS),
    parameter integer BIN_W = $clog2((DEPTH + BANKS - 1) / BANKS + 1),
    parameter integer COUNT_W = $clog2(DEPTH + 1)
) (
    input wire i_clk,
    input wire i_push, i_pop,
    input wire [INDEX_W-1:0] i_write_bank, i_read_bank,
    output wire [BANKS*BIN_W-1:0] o_bins,
    output reg [INDEX_W-1:0] o_scan_index,
    output reg [COUNT_W-1:0] o_scan_acc,
    output reg [COUNT_W-1:0] o_total,
    output reg o_report_valid
);
    reg [BIN_W-1:0] bins [0:BANKS-1];
    wire [COUNT_W:0] folded;
    assign folded = {1'b0, o_scan_acc} + bins[o_scan_index]
                  + ((i_push && i_write_bank <= o_scan_index) ? 1'b1 : 1'b0)
                  - ((i_pop && i_read_bank <= o_scan_index) ? 1'b1 : 1'b0);

    genvar b;
    generate for (b = 0; b < BANKS; b = b + 1) begin: export_bins
        assign o_bins[b*BIN_W +: BIN_W] = bins[b];
    end endgenerate

    integer n;
    initial begin
        o_scan_index = {INDEX_W{1'b0}};
        o_scan_acc = {COUNT_W{1'b0}};
        o_total = {COUNT_W{1'b0}};
        o_report_valid = 1'b0;
        for (n = 0; n < BANKS; n = n + 1)
            bins[n] = {BIN_W{1'b0}};
    end

    always @(posedge i_clk) begin
        o_report_valid <= 1'b0;
        for (n = 0; n < BANKS; n = n + 1) begin
            case ({(i_push && i_write_bank == n),
                   (i_pop && i_read_bank == n)})
                2'b10: bins[n] <= bins[n] + 1'b1;
                2'b01: bins[n] <= bins[n] - 1'b1;
                default: begin end
            endcase
        end
        if (i_push || i_pop) begin
            if (o_scan_index == BANKS - 1) begin
                o_total <= folded[COUNT_W-1:0];
                o_report_valid <= 1'b1;
                o_scan_index <= {INDEX_W{1'b0}};
                o_scan_acc <= {COUNT_W{1'b0}};
            end else begin
                o_scan_index <= o_scan_index + 1'b1;
                o_scan_acc <= folded[COUNT_W-1:0];
            end
        end
    end
endmodule

module scoped_nextline_prefetch #(
    parameter integer ADDR_W = 8,
    parameter integer DEPTH = 96,
    parameter integer SURVEY_BANKS = 8
) (
    input  wire                  i_clk,
    input  wire                  i_miss_valid,
    output wire                  o_miss_ready,
    input  wire [ADDR_W-1:0]     i_miss_line,
    input  wire                  i_region_begin,
    input  wire                  i_region_end,
    output wire                  o_fetch_valid,
    input  wire                  i_fetch_ready,
    output wire [ADDR_W-1:0]     o_fetch_line,
    output reg  [ADDR_W-1:0]     o_last_miss_line,
    output reg  [ADDR_W-1:0]     o_issued_count,
    output wire [SURVEY_BANKS*$clog2((DEPTH+SURVEY_BANKS-1)/SURVEY_BANKS+1)-1:0] o_bank_occupancy,
    output wire [$clog2(DEPTH+1)-1:0] o_bank_total,
    output wire o_bank_report_valid
);

    localparam integer Q_W = ($clog2(DEPTH + 1) < 8)
                             ? 8 : $clog2(DEPTH + 1);
    localparam [Q_W-1:0] Q_ZERO = {Q_W{1'b0}};
    localparam [Q_W-1:0] Q_ONE = {{(Q_W-1){1'b0}}, 1'b1};
    localparam [Q_W-1:0] CAPACITY = DEPTH;
    localparam [Q_W:0] CAPACITY_EXT = DEPTH;
    localparam [Q_W-1:0] LAST_SLOT = DEPTH - 1;
    localparam [ADDR_W-1:0] LINE_ONE =
        {{(ADDR_W-1){1'b0}}, 1'b1};

    reg [ADDR_W-1:0] prefetch_q [0:DEPTH-1];
    reg [Q_W-1:0] rd_ptr;
    reg [Q_W-1:0] wr_ptr;
    reg [Q_W-1:0] used;
    reg have_data;
    reg have_space;
    reg window;
    reg past_valid;

    wire push;
    wire pop;
    wire [Q_W-1:0] next_used;
    localparam integer SURVEY_INDEX_W = $clog2(SURVEY_BANKS);
    localparam integer SURVEY_BIN_W = $clog2((DEPTH+SURVEY_BANKS-1)/SURVEY_BANKS+1);
    localparam integer SURVEY_COUNT_W = $clog2(DEPTH+1);
    wire [SURVEY_INDEX_W-1:0] survey_index;
    wire [SURVEY_COUNT_W-1:0] survey_acc;
    wire [SURVEY_INDEX_W-1:0] survey_write_bank, survey_read_bank;
    assign survey_write_bank = wr_ptr % SURVEY_BANKS;
    assign survey_read_bank = rd_ptr % SURVEY_BANKS;

    prefetch_bank_survey #(
        .DEPTH(DEPTH), .BANKS(SURVEY_BANKS)
    ) bank_survey (
        .i_clk(i_clk), .i_push(push), .i_pop(pop),
        .i_write_bank(survey_write_bank), .i_read_bank(survey_read_bank),
        .o_bins(o_bank_occupancy), .o_scan_index(survey_index),
        .o_scan_acc(survey_acc), .o_total(o_bank_total),
        .o_report_valid(o_bank_report_valid)
    );

    always @(posedge i_clk) begin
        if (o_bank_report_valid)
            assert (o_bank_total == used);
    end

    assign o_miss_ready = have_space;
    assign o_fetch_valid = have_data;
    assign o_fetch_line = prefetch_q[rd_ptr];
    assign push = i_miss_valid && o_miss_ready;
    assign pop = o_fetch_valid && i_fetch_ready;
    assign next_used = (push && !pop) ? (used + Q_ONE) :
                       (pop && !push) ? (used - Q_ONE) : used;

    integer init_i;
    initial begin
        rd_ptr = Q_ZERO;
        wr_ptr = Q_ZERO;
        used = Q_ZERO;
        have_data = 1'b0;
        have_space = 1'b1;
        window = 1'b0;
        past_valid = 1'b0;
        o_last_miss_line = {ADDR_W{1'b0}};
        o_issued_count = {ADDR_W{1'b0}};
        for (init_i = 0; init_i < DEPTH; init_i = init_i + 1)
            prefetch_q[init_i] = {ADDR_W{1'b0}};
    end

    // Each accepted demand miss creates exactly one next-line request.
    // A full queue refuses new misses, even if a dequeue occurs that cycle.
    always @(posedge i_clk) begin
        if (push || pop) begin
            used <= next_used;
            have_data <= (next_used != Q_ZERO);
            have_space <= (next_used < CAPACITY);
            past_valid <= 1'b1;
        end

        if (push) begin
            prefetch_q[wr_ptr] <= i_miss_line + LINE_ONE;
            o_last_miss_line <= i_miss_line;
            wr_ptr <= (wr_ptr == LAST_SLOT)
                      ? Q_ZERO : (wr_ptr + Q_ONE);

            // Q: accepted begin marker. R: accepted end marker.
            // End wins if both metadata bits accompany the same miss.
            if (i_region_end)
                window <= 1'b0;
            else if (i_region_begin)
                window <= 1'b1;
        end

        if (pop) begin
            rd_ptr <= (rd_ptr == LAST_SLOT)
                      ? Q_ZERO : (rd_ptr + Q_ONE);
            o_issued_count <= o_issued_count + LINE_ONE;
        end
    end

    // Idle condition: i_miss_valid=0 and i_fetch_ready=0.
    // Every register, including the scope and checker-valid state, then holds.
    // Absence within the window: a live unissued head and replacement of
    // its address must never coexist. An unchanged issue counter means
    // that no output handshake occurred during the sampled transition.
    always @(posedge i_clk) begin
        if (past_valid && window && $past(o_fetch_valid) &&
            $stable(o_issued_count))
            assert ($stable(o_fetch_line));
    end

endmodule
