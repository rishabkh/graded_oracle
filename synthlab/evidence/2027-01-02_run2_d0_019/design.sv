module hd_cell_karatsuba_watchdog #(
    parameter integer WORD_W = 128,
    parameter integer DEADLINE = 4
) (
    input  wire                    clk,
    input  wire                    i_ce,
    input  wire                    in_valid,
    output wire                    in_ready,
    input  wire [WORD_W-1:0]       in_a,
    input  wire [WORD_W-1:0]       in_b,
    output wire                    out_valid,
    output wire [2*WORD_W-1:0]     out_data
);
    // WORD_W is even and at least four; DEADLINE is positive.
    // The input has valid/ready back-pressure. The result stream has
    // an always-ready sink: out_valid identifies its transfer edge.
    // All transfers and watchdog ticks are qualified by i_ce.
    localparam integer HALF_W = WORD_W / 2;
    localparam integer PART_W = 2 * HALF_W;
    localparam integer EDGE_W = PART_W + 1;
    localparam integer SUM_W = 2 * (HALF_W + 1);
    localparam integer PROD_W = 2 * WORD_W;
    localparam integer COUNT_W = (DEADLINE < 2) ? 1 : $clog2(DEADLINE + 1);

    localparam [COUNT_W-1:0] DEADLINE_LOAD = DEADLINE;
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};

    reg [PART_W-1:0] part_ll;
    reg [PART_W-1:0] part_hh;
    reg [SUM_W-1:0] part_sum;
    reg [EDGE_W-1:0] edge_total;
    reg [SUM_W-1:0] middle;
    reg [PROD_W-1:0] product_q;
    reg outstanding;
    reg [COUNT_W-1:0] remaining;
    reg done_epoch;
    reg budget_epoch;
    reg window;
    reg pv;

    // Three-multiplication Karatsuba datapath.
    wire [HALF_W:0] a_halves_sum;
    wire [HALF_W:0] b_halves_sum;
    wire [PART_W-1:0] ll_next;
    wire [PART_W-1:0] hh_next;
    wire [SUM_W-1:0] sum_next;
    wire [EDGE_W-1:0] edge_next;
    wire [SUM_W-1:0] middle_next;
    wire [PROD_W-1:0] product_next;

    assign a_halves_sum = {1'b0, in_a[HALF_W-1:0]}
                        + {1'b0, in_a[WORD_W-1:HALF_W]};
    assign b_halves_sum = {1'b0, in_b[HALF_W-1:0]}
                        + {1'b0, in_b[WORD_W-1:HALF_W]};
    assign ll_next = in_a[HALF_W-1:0] * in_b[HALF_W-1:0];
    assign hh_next = in_a[WORD_W-1:HALF_W] * in_b[WORD_W-1:HALF_W];
    assign sum_next = a_halves_sum * b_halves_sum;
    assign edge_next = {1'b0, ll_next} + {1'b0, hh_next};
    assign middle_next = sum_next
                       - {{(SUM_W-EDGE_W){1'b0}}, edge_next};
    assign product_next = {{(PROD_W-PART_W){1'b0}}, ll_next}
                        + ({{(PROD_W-SUM_W){1'b0}}, middle_next} << HALF_W)
                        + ({{(PROD_W-PART_W){1'b0}}, hh_next} << (2*HALF_W));

    // Registered recombination checkpoints qualify publication.
    wire edge_ok;
    wire middle_ok;
    wire product_ok;
    wire integrity_ok;

    assign edge_ok = edge_total
                   == ({1'b0, part_ll} + {1'b0, part_hh});
    assign middle_ok = middle
                     == (part_sum - {{(SUM_W-EDGE_W){1'b0}}, edge_total});
    assign product_ok = product_q
                      == ({{(PROD_W-PART_W){1'b0}}, part_ll}
                        + ({{(PROD_W-SUM_W){1'b0}}, middle} << HALF_W)
                        + ({{(PROD_W-PART_W){1'b0}}, part_hh} << (2*HALF_W)));
    assign integrity_ok = edge_ok && middle_ok && product_ok;

    assign in_ready = i_ce && !outstanding;
    assign out_valid = i_ce && outstanding && integrity_ok;
    assign out_data = product_q;

    initial begin
        part_ll = {PART_W{1'b0}};
        part_hh = {PART_W{1'b0}};
        part_sum = {SUM_W{1'b0}};
        edge_total = {EDGE_W{1'b0}};
        middle = {SUM_W{1'b0}};
        product_q = {PROD_W{1'b0}};
        outstanding = 1'b0;
        remaining = COUNT_ZERO;
        done_epoch = 1'b0;
        budget_epoch = 1'b0;
        window = 1'b0;
        pv = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            // Q: accepted request. R: an idle delimiter after completion.
            // The window stays armed throughout the outstanding interval
            // and through the response edge; later requests can reopen it.
            if (in_valid && in_ready)
                window <= 1'b1;
            else if (!outstanding)
                window <= 1'b0;

            if (!outstanding) begin
                if (in_valid && in_ready) begin
                    part_ll <= ll_next;
                    part_hh <= hh_next;
                    part_sum <= sum_next;
                    edge_total <= edge_next;
                    middle <= middle_next;
                    product_q <= product_next;
                    outstanding <= 1'b1;
                    remaining <= DEADLINE_LOAD;
                end
            end else if (integrity_ok) begin
                // Publication does not require another input request.
                outstanding <= 1'b0;
                remaining <= COUNT_ZERO;
                done_epoch <= !done_epoch;
                budget_epoch <= !budget_epoch;
            end else if (remaining != COUNT_ZERO) begin
                remaining <= remaining - COUNT_ONE;
                if (remaining == COUNT_ONE)
                    budget_epoch <= !budget_epoch;
            end
        end
    end

    // budget_epoch advances when the countdown is closed, either by a
    // response or by expiration. An unchanged response epoch therefore
    // requires an unchanged budget epoch: no outstanding request expires
    // inside the latched window. The bound counts enabled clocks.
    always @(posedge clk) begin
        if (pv && window && $stable(done_epoch))
            assert ($stable(budget_epoch));
    end
endmodule
