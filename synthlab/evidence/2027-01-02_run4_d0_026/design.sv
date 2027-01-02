module serial_scan_sequence #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  rst,
    input  wire                  i_ce,
    input  wire                  scope_q,
    input  wire                  scope_r,
    input  wire                  scan_mode,
    input  wire                  scan_bit,
    output wire                  scan_out,
    output reg                   arm_evt,
    output reg                   start_evt,
    output reg                   finish_evt,
    output reg  [WORD_W-1:0]      finished_word
);
    localparam [WORD_W-1:0] ST_ARM      = 64'd0;
    localparam [WORD_W-1:0] ST_TRANSFER = 64'd1;
    localparam [WORD_W-1:0] ST_START    = 64'd2;
    localparam [WORD_W-1:0] ST_FINISH   = 64'd3;
    localparam [WORD_W-1:0] ST_RECOVER  = 64'd4;
    localparam [WORD_W-1:0] ONE         = 64'd1;

    reg window;
    reg [WORD_W-1:0] phase;
    reg [WORD_W-1:0] frame_id;
    reg [WORD_W-1:0] arm_total;
    reg [WORD_W-1:0] start_total;
    reg [WORD_W-1:0] finish_total;
    reg arm_seen;
    reg start_seen;

    // One bit in each L1 and L2 cell; WORD_W cells form a scan bank.
    // This is its synchronous, master-clock-boundary model. Distinct
    // system, scan and transfer ticks model the nonoverlapping latch clocks.
    reg [WORD_W-1:0] l1;
    reg [WORD_W-1:0] l2;

    wire [WORD_W-1:0] scan_data = {l2[WORD_W-2:0], scan_bit};
    wire [WORD_W-1:0] arm_data = scan_mode ? scan_data : frame_id;
    wire active_tick = i_ce && !rst && window && !scope_r;
    wire l1_system_tick = active_tick && (phase == ST_ARM) && !scan_mode;
    wire l1_scan_tick = active_tick && (phase == ST_ARM) && scan_mode;
    wire l2_tick = active_tick && (phase == ST_TRANSFER);

    assign scan_out = l2[WORD_W-1];

    genvar b;
    generate
        for (b = 0; b < WORD_W; b = b + 1) begin : lssd_cell
            initial begin
                l1[b] = 1'b0;
                l2[b] = 1'b0;
            end

            always @(posedge clk) begin
                if (i_ce && rst) begin
                    l1[b] <= 1'b0;
                    l2[b] <= 1'b0;
                end else begin
                    if (l1_system_tick)
                        l1[b] <= frame_id[b];
                    else if (l1_scan_tick)
                        l1[b] <= scan_data[b];
                    if (l2_tick)
                        l2[b] <= l1[b];
                end
            end
        end
    endgenerate

    initial begin
        window = 1'b0;
        phase = ST_ARM;
        frame_id = 64'd0;
        arm_total = 64'd0;
        start_total = 64'd0;
        finish_total = 64'd0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        arm_evt = 1'b0;
        start_evt = 1'b0;
        finish_evt = 1'b0;
        finished_word = 64'd0;
    end

    // Autonomous diagnostic sequence, not a request/response interface.
    // Scan pins are sampled only on scan ticks. Otherwise an internally
    // generated word is captured. Each round arms, transfers, starts,
    // finishes and recovers without needing any subsequent input.
    // Event strobes and all state freeze when i_ce is low.
    always @(posedge clk) begin
        if (i_ce) begin
            if (rst) begin
                window <= 1'b0;
                phase <= ST_ARM;
                frame_id <= 64'd0;
                arm_total <= 64'd0;
                start_total <= 64'd0;
                finish_total <= 64'd0;
                arm_seen <= 1'b0;
                start_seen <= 1'b0;
                arm_evt <= 1'b0;
                start_evt <= 1'b0;
                finish_evt <= 1'b0;
                finished_word <= 64'd0;
            end else if (scope_r || (scope_q && !window)) begin
                // Q opens a persistent window; R closes it with priority.
                window <= !scope_r;
                phase <= ST_ARM;
                arm_total <= 64'd0;
                start_total <= 64'd0;
                finish_total <= 64'd0;
                arm_seen <= 1'b0;
                start_seen <= 1'b0;
                arm_evt <= 1'b0;
                start_evt <= 1'b0;
                finish_evt <= 1'b0;
                finished_word <= 64'd0;
            end else if (window) begin
                arm_evt <= 1'b0;
                start_evt <= 1'b0;
                finish_evt <= 1'b0;

                case (phase)
                    ST_ARM: begin
                        arm_evt <= 1'b1;
                        arm_seen <= 1'b1;
                        start_seen <= 1'b0;
                        arm_total <= arm_total + arm_data;
                        frame_id <= frame_id + ONE;
                        phase <= ST_TRANSFER;
                    end
                    ST_TRANSFER: begin
                        phase <= ST_START;
                    end
                    ST_START: begin
                        start_evt <= 1'b1;
                        start_seen <= 1'b1;
                        start_total <= start_total + l2;
                        phase <= ST_FINISH;
                    end
                    ST_FINISH: begin
                        finish_evt <= 1'b1;
                        finish_total <= finish_total + l2;
                        finished_word <= l2;
                        phase <= ST_RECOVER;
                    end
                    ST_RECOVER: begin
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                        phase <= ST_ARM;
                    end
                    default: begin
                        phase <= ST_ARM;
                        arm_total <= 64'd0;
                        start_total <= 64'd0;
                        finish_total <= 64'd0;
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                    end
                endcase
            end
        end
    end

    // Chain precedence within the latched scope. The seen bits remember
    // earlier events; modular word totals associate the ordered events
    // with the same captured-word stream.
    assert property (
        !window ||
        ((!start_evt ||
          (arm_seen && (start_total == arm_total))) &&
         (!finish_evt ||
          (arm_seen && start_seen &&
           (finish_total == start_total) &&
           (finish_total == arm_total))))
    );
endmodule
