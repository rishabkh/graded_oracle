module ring_epoch_scheduler #(
    parameter integer WIDTH = 64,
    parameter integer STAGE_GAP = 8
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 i_ce,
    output wire                 retire_phase,
    output wire [WIDTH-1:0]     retired_epoch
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

    wire issue_pending;
    wire execute_pending;

    assign issue_pending = |token[STAGE_GAP:1];
    assign execute_pending = |token[2*STAGE_GAP:STAGE_GAP+1];
    assign retire_phase = token[2*STAGE_GAP+1];
    assign retired_epoch = retire_count;

    initial begin
        token = ONE;
        issue_count = ZERO;
        execute_count = ZERO;
        retire_count = ZERO;
        launch_shadow = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            token <= ONE;
            issue_count <= ZERO;
            execute_count <= ZERO;
            retire_count <= ZERO;
            launch_shadow <= ZERO;
        end else if (i_ce) begin
            token <= {token[WIDTH-2:0], token[WIDTH-1]};

            // Begin an internally scheduled epoch and remember its identifier.
            if (token[0]) begin
                issue_count <= issue_count + ONE;
                launch_shadow <= issue_count + ONE;
            end

            if (token[STAGE_GAP])
                execute_count <= execute_count + ONE;

            if (token[2*STAGE_GAP])
                retire_count <= retire_count + ONE;
        end
    end

    // Each newly observed retirement must match the earlier launch record.
    // retire_phase initializes low, so no initial rising edge is observed.
    always @(posedge clk) begin
        if ($rose(retire_phase))
            assert (retired_epoch == launch_shadow);
    end
endmodule
