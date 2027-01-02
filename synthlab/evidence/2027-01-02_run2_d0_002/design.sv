module spi_select_accounting #(
    parameter integer NUM_SLAVES = 4,
    parameter integer COUNT_W = 32
) (
    input  wire                       clk,
    input  wire                       i_ce,
    input  wire                       i_cmd_valid,
    output wire                       o_cmd_ready,
    input  wire [COUNT_W-1:0]         i_slave,
    input  wire [COUNT_W-1:0]         i_setup_wait,
    input  wire [COUNT_W-1:0]         i_transfer_wait,
    input  wire [COUNT_W-1:0]         i_hold_wait,
    input  wire [COUNT_W-1:0]         i_gap_wait,
    output wire [NUM_SLAVES-1:0]     o_cs_n,
    output wire                       o_transfer_window,
    output wire                       o_result_valid,
    input  wire                       i_result_ready,
    output wire [COUNT_W-1:0]         o_result_slave,
    output wire [COUNT_W-1:0]         o_outstanding
);
    localparam logic [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam logic [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam logic [COUNT_W-1:0] SLAVE_LIMIT = COUNT_W'(NUM_SLAVES);

    typedef enum logic [2:0] {
        IDLE     = 3'd0,
        SELECT   = 3'd1,
        SETUP    = 3'd2,
        TRANSFER = 3'd3,
        HOLD     = 3'd4,
        GAP      = 3'd5,
        REPORT   = 3'd6
    } state_t;

    state_t state;
    logic [COUNT_W-1:0] selected_slave;
    logic [COUNT_W-1:0] setup_cfg, transfer_cfg, hold_cfg, gap_cfg;
    logic [COUNT_W-1:0] delay_count;
    logic [COUNT_W-1:0] accepted_total, asserted_total;
    logic [COUNT_W-1:0] released_total, retired_total;
    logic before_last_slave_done;
    logic pv;

    wire cs_active;
    wire [NUM_SLAVES-1:0] selected_mask;

    assign cs_active = (state == SETUP) ||
                       (state == TRANSFER) ||
                       (state == HOLD);
    assign selected_mask = {{(NUM_SLAVES-1){1'b0}}, 1'b1}
                           << selected_slave;
    assign o_cs_n = ~(selected_mask & {NUM_SLAVES{cs_active}});
    assign o_transfer_window = (state == TRANSFER);

    // Enable qualifies both interfaces. Unsupported slave numbers are refused.
    assign o_cmd_ready = i_ce && (state == IDLE) &&
                         (i_slave < SLAVE_LIMIT);
    assign o_result_valid = i_ce && (state == REPORT);
    assign o_result_slave = selected_slave;

    // Modular event totals provide a wrap-safe outstanding-command count.
    assign o_outstanding = accepted_total - retired_total;

    initial begin
        state = IDLE;
        selected_slave = ZERO;
        setup_cfg = ZERO;
        transfer_cfg = ZERO;
        hold_cfg = ZERO;
        gap_cfg = ZERO;
        delay_count = ZERO;
        accepted_total = ZERO;
        asserted_total = ZERO;
        released_total = ZERO;
        retired_total = ZERO;
        before_last_slave_done = 1'b1;
        pv = 1'b0;
    end

    // Each timed phase includes its terminal cycle plus the programmed waits.
    // Once accepted, a command advances without any subsequent input command.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            // End the observation scope at the first retired last-slave command.
            if (o_result_valid && i_result_ready &&
                (selected_slave == SLAVE_LIMIT - ONE))
                before_last_slave_done <= 1'b0;

            case (state)
                IDLE: begin
                    if (i_cmd_valid && o_cmd_ready) begin
                        selected_slave <= i_slave;
                        setup_cfg <= i_setup_wait;
                        transfer_cfg <= i_transfer_wait;
                        hold_cfg <= i_hold_wait;
                        gap_cfg <= i_gap_wait;
                        accepted_total <= accepted_total + ONE;
                        state <= SELECT;
                    end
                end

                SELECT: begin
                    asserted_total <= asserted_total + ONE;
                    delay_count <= setup_cfg;
                    state <= SETUP;
                end

                SETUP: begin
                    if (delay_count != ZERO)
                        delay_count <= delay_count - ONE;
                    else begin
                        delay_count <= transfer_cfg;
                        state <= TRANSFER;
                    end
                end

                TRANSFER: begin
                    if (delay_count != ZERO)
                        delay_count <= delay_count - ONE;
                    else begin
                        delay_count <= hold_cfg;
                        state <= HOLD;
                    end
                end

                HOLD: begin
                    if (delay_count != ZERO)
                        delay_count <= delay_count - ONE;
                    else begin
                        released_total <= released_total + ONE;
                        delay_count <= gap_cfg;
                        state <= GAP;
                    end
                end

                GAP: begin
                    if (delay_count != ZERO)
                        delay_count <= delay_count - ONE;
                    else
                        state <= REPORT;
                end

                REPORT: begin
                    if (o_result_valid && i_result_ready) begin
                        retired_total <= retired_total + ONE;
                        state <= IDLE;
                    end
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end

    // Before the scope-ending completion, every CS assertion sees at most
    // one accepted command that has not yet retired.
    always @(posedge clk) begin
        if (pv && before_last_slave_done && $rose(cs_active))
            assert (o_outstanding <= ONE);
    end
endmodule
