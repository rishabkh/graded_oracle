module ring_epoch_scheduler #(
    parameter integer WIDTH = 64,
    parameter integer STAGE_GAP = 8,
    parameter integer EPOCH_DEPTH = 8
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 i_ce,
    output wire                 retire_phase,
    output wire [WIDTH-1:0]     retired_epoch,
    output wire                 epoch_ready,
    output wire [$clog2(EPOCH_DEPTH):0] queued_epochs
);
    // Supported geometry: STAGE_GAP >= 1,
    // WIDTH >= 2*STAGE_GAP + 2.
    // This is an autonomous accelerator phase scheduler, not an item queue.
    // Phase indications remain asserted when the scheduler is paused.
    localparam [WIDTH-1:0] ZERO = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] ONE = {{(WIDTH-1){1'b0}}, 1'b1};

    reg [WIDTH-1:0] token;
    reg [WIDTH-1:0] issue_count;
    reg [WIDTH-1:0] execute_count;
    reg [WIDTH-1:0] retire_count;
    reg [WIDTH-1:0] launch_shadow;
    localparam integer EPOCH_AW = $clog2(EPOCH_DEPTH);
    reg [WIDTH-1:0] epoch_fifo [0:EPOCH_DEPTH-1];
    reg [EPOCH_AW:0] epoch_wr, epoch_rd;
    reg [WIDTH-1:0] prepared_epoch;
    wire epoch_empty;
    wire epoch_full;
    wire epoch_offer;
    wire epoch_push;
    wire epoch_take;
    integer epoch_idx;

    wire issue_pending;
    wire execute_pending;

    assign issue_pending = |token[STAGE_GAP:1];
    assign execute_pending = |token[2*STAGE_GAP:STAGE_GAP+1];
    assign retire_phase = token[2*STAGE_GAP+1];
    assign retired_epoch = retire_count;
    assign epoch_empty = (epoch_wr == epoch_rd);
    assign epoch_full = (epoch_wr[EPOCH_AW] != epoch_rd[EPOCH_AW]) &&
                        (epoch_wr[EPOCH_AW-1:0] == epoch_rd[EPOCH_AW-1:0]);
    assign epoch_offer = 1'b1;
    assign epoch_ready = i_ce && !epoch_full;
    assign epoch_push = epoch_offer && epoch_ready;
    assign epoch_take = i_ce && token[0] && !epoch_empty;
    assign queued_epochs = epoch_wr - epoch_rd;

    initial begin
        token = ONE;
        issue_count = ZERO;
        execute_count = ZERO;
        retire_count = ZERO;
        launch_shadow = ZERO;
        epoch_wr = 0;
        epoch_rd = 0;
        prepared_epoch = ZERO;
        for (epoch_idx = 0; epoch_idx < EPOCH_DEPTH; epoch_idx = epoch_idx + 1)
            epoch_fifo[epoch_idx] = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            token <= ONE;
            issue_count <= ZERO;
            execute_count <= ZERO;
            retire_count <= ZERO;
            launch_shadow <= ZERO;
            epoch_wr <= 0;
            epoch_rd <= 0;
            prepared_epoch <= ZERO;
            for (epoch_idx = 0; epoch_idx < EPOCH_DEPTH; epoch_idx = epoch_idx + 1)
                epoch_fifo[epoch_idx] <= ZERO;
        end else if (i_ce) begin
            if (epoch_push) begin
                epoch_fifo[epoch_wr[EPOCH_AW-1:0]] <= prepared_epoch + ONE;
                prepared_epoch <= prepared_epoch + ONE;
                epoch_wr <= epoch_wr + 1'b1;
            end
            if (epoch_take)
                epoch_rd <= epoch_rd + 1'b1;
            if (!token[0] || !epoch_empty)
                token <= {token[WIDTH-2:0], token[WIDTH-1]};

            // Begin an internally scheduled epoch and remember its identifier.
            if (epoch_take) begin
                issue_count <= epoch_fifo[epoch_rd[EPOCH_AW-1:0]];
                launch_shadow <= issue_count + ONE;
            end

            if (token[STAGE_GAP])
                execute_count <= execute_count + ONE;

            if (token[2*STAGE_GAP])
                retire_count <= retire_count + ONE;
        end
    end
    always @(posedge clk) begin
        if (epoch_take)
            assert (epoch_fifo[epoch_rd[EPOCH_AW-1:0]] == issue_count + ONE);
    end

    // Each newly observed retirement must match the earlier launch record.
    // retire_phase initializes low, so no initial rising edge is observed.
    always @(posedge clk) begin
        if ($rose(retire_phase))
            assert (retired_epoch == launch_shadow);
    end
endmodule
