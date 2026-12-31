module gamma_command_queue #(
    parameter integer DEPTH = 6,
    parameter [31:0] STEP = 32'd4,
    parameter integer CW = $clog2(DEPTH+1)
) (
    input wire clk, i_ce,
    input wire cfg_valid, in_valid,
    input wire [31:0] cfg_index, cfg_value,
    input wire [31:0] in_red, in_green, in_blue,
    output wire cfg_ready, in_ready,
    output wire head_valid, head_cfg,
    input wire head_ready,
    output wire [31:0] head_red, head_green, head_blue,
    output reg [CW-1:0] count, triplets,
    output reg [31:0] reservation_tail
);
    reg [31:0] red_fifo [0:DEPTH-1];
    reg [31:0] green_fifo [0:DEPTH-1];
    reg [31:0] blue_fifo [0:DEPTH-1];
    reg [DEPTH-1:0] is_cfg;
    reg prefer_cfg;
    wire pop = i_ce && head_valid && head_ready;
    wire room = (count < DEPTH) || pop;
    wire push_cfg = cfg_valid && cfg_ready;
    wire push_rgb = in_valid && in_ready;
    wire push = push_cfg || push_rgb;
    wire [CW-1:0] wr_slot = count - pop;
    assign cfg_ready = i_ce && room && (!in_valid || prefer_cfg);
    assign in_ready = i_ce && room && (!cfg_valid || !prefer_cfg);
    assign head_valid = (count != 0);
    assign head_cfg = is_cfg[0];
    assign head_red = red_fifo[0];
    assign head_green = green_fifo[0];
    assign head_blue = blue_fifo[0];
    integer j, k;
    initial begin
        count = {CW{1'b0}};
        reservation_tail = 32'd0;
        prefer_cfg = 1'b1;
        is_cfg = {DEPTH{1'b1}};
        for (j = 32'd0; j < DEPTH; j = j + 32'd1) begin
            red_fifo[j] = 32'd0;
            green_fifo[j] = 32'd0;
            blue_fifo[j] = 32'd0;
        end
    end
    always @(*) begin
        triplets = {CW{1'b0}};
        for (k = 32'd0; k < DEPTH; k = k + 32'd1)
            if (k < count && !is_cfg[k])
                triplets = triplets + 1'b1;
    end
    always @(posedge clk) begin
        if (i_ce) begin
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
            endcase
            if (pop) begin
                for (j = 32'd0; j < DEPTH-1; j = j + 32'd1) begin
                    red_fifo[j] <= red_fifo[j+1];
                    green_fifo[j] <= green_fifo[j+1];
                    blue_fifo[j] <= blue_fifo[j+1];
                    is_cfg[j] <= is_cfg[j+1];
                end
            end
            if (push) begin
                red_fifo[wr_slot] <= push_cfg ? cfg_index : in_red;
                green_fifo[wr_slot] <= push_cfg ? cfg_value : in_green;
                blue_fifo[wr_slot] <= push_cfg ? 32'd0 : in_blue;
                is_cfg[wr_slot] <= push_cfg;
                prefer_cfg <= !push_cfg;
            end
            if (push_rgb)
                reservation_tail <= reservation_tail + STEP;
        end
    end
endmodule

module gamma_triplet_deadline #(
    parameter integer ENTRIES = 16,
    parameter [31:0] LATENCY = 32'd4,
    parameter integer QUEUE_DEPTH = 6
) (
    input  wire        clk,
    input  wire        i_ce,

    input  wire        cfg_valid,
    output wire        cfg_ready,
    input  wire [31:0] cfg_index,
    input  wire [31:0] cfg_value,

    input  wire        in_valid,
    output wire        in_ready,
    input  wire [31:0] in_red,
    input  wire [31:0] in_green,
    input  wire [31:0] in_blue,

    output reg         out_valid,
    input  wire        out_ready,
    output reg  [31:0] out_red,
    output reg  [31:0] out_green,
    output reg  [31:0] out_blue,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queued_commands,
    output wire [31:0] queued_goal_tail
);

    // LATENCY must be at least two. All transfers and latency accounting
    // use enabled clock edges: i_ce && valid && ready.
    // Deasserting i_ce freezes every register, including output valid/data.
    reg [31:0] gamma_lut [0:ENTRIES-1];
    reg [31:0] red_intensity, green_intensity, blue_intensity;
    reg [31:0] red_sample, green_sample, blue_sample;

    // Independent lane scheduling cursors use native strides of 1, 3, 5.
    // Goals reserve the completion position for the accepted triplet.
    reg [31:0] red_cursor, green_cursor, blue_cursor;
    reg [31:0] red_goal, green_goal, blue_goal;
    reg [31:0] deadline;
    reg pending;
    reg pv;

    wire deadline_expired = (deadline == 32'd0);
    wire available = !pending && !out_valid && deadline_expired;
    wire [$clog2(QUEUE_DEPTH+1)-1:0] q_triplets;
    wire q_valid, q_cfg;
    wire [31:0] q_red, q_green, q_blue;
    wire q_pop = i_ce && available && q_valid;
    wire [31:0] q_issue_goal = queued_goal_tail - (q_triplets * LATENCY) + LATENCY;
    gamma_command_queue #(.DEPTH(QUEUE_DEPTH), .STEP(LATENCY)) commands (
        .clk(clk), .i_ce(i_ce), .cfg_valid(cfg_valid), .in_valid(in_valid),
        .cfg_index(cfg_index), .cfg_value(cfg_value),
        .in_red(in_red), .in_green(in_green), .in_blue(in_blue),
        .cfg_ready(cfg_ready), .in_ready(in_ready),
        .head_valid(q_valid), .head_ready(available), .head_cfg(q_cfg),
        .head_red(q_red), .head_green(q_green), .head_blue(q_blue),
        .count(queued_commands), .triplets(q_triplets), .reservation_tail(queued_goal_tail)
    );

    wire red_last = (red_goal == red_cursor + 32'd1);
    wire green_last = (green_goal == green_cursor + 32'd3);
    wire blue_last = (blue_goal == blue_cursor + 32'd5);

    integer n;
    initial begin
        for (n = 32'd0; n < ENTRIES; n = n + 32'd1)
            gamma_lut[n] = n;
        red_intensity = 32'd0;
        green_intensity = 32'd0;
        blue_intensity = 32'd0;
        red_sample = 32'd0;
        green_sample = 32'd0;
        blue_sample = 32'd0;
        red_cursor = 32'd0;
        green_cursor = 32'd0;
        blue_cursor = 32'd0;
        red_goal = 32'd0;
        green_goal = 32'd0;
        blue_goal = 32'd0;
        deadline = 32'd0;
        pending = 1'b0;
        pv = 1'b0;
        out_valid = 1'b0;
        out_red = 32'd0;
        out_green = 32'd0;
        out_blue = 32'd0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            if (out_valid && out_ready)
                out_valid <= 1'b0;

            // FIFO order keeps writes ahead of the samples that use them.
            if (q_pop && q_cfg)
                gamma_lut[q_red % ENTRIES] <= q_green;

            if (q_pop && !q_cfg) begin
                red_intensity <= q_red;
                green_intensity <= q_green;
                blue_intensity <= q_blue;
                red_goal <= q_issue_goal;
                green_goal <= q_issue_goal + (q_issue_goal << 32'd1);
                blue_goal <= q_issue_goal + (q_issue_goal << 32'd2);
                deadline <= LATENCY;
                pending <= 1'b1;
            end else begin
                if (deadline != 32'd0)
                    deadline <= deadline - 32'd1;

                if (red_cursor != red_goal)
                    red_cursor <= red_cursor + 32'd1;
                if (green_cursor != green_goal)
                    green_cursor <= green_cursor + 32'd3;
                if (blue_cursor != blue_goal)
                    blue_cursor <= blue_cursor + 32'd5;

                if (pending) begin
                    // Each lane reads the shared writable gamma table on
                    // its penultimate scheduling position.
                    if (red_goal == red_cursor + 32'd2)
                        red_sample <= gamma_lut[red_intensity % ENTRIES];
                    if (green_goal == green_cursor + 32'd6)
                        green_sample <= gamma_lut[green_intensity % ENTRIES];
                    if (blue_goal == blue_cursor + 32'd10)
                        blue_sample <= gamma_lut[blue_intensity % ENTRIES];

                    // Publish only a complete triplet. Receiver readiness
                    // never controls lookup progress or publication.
                    if (red_last && green_last && blue_last) begin
                        out_red <= red_sample;
                        out_green <= green_sample;
                        out_blue <= blue_sample;
                        out_valid <= 1'b1;
                        pending <= 1'b0;
                    end
                end
            end
        end
    end

    always @(posedge clk) begin
        if (pv && q_pop && !q_cfg)
            assert ((q_issue_goal == red_cursor + LATENCY)
                && (q_issue_goal + (q_issue_goal << 32'd1) == green_cursor + LATENCY + (LATENCY << 32'd1))
                && (q_issue_goal + (q_issue_goal << 32'd2) == blue_cursor + LATENCY + (LATENCY << 32'd2)));
    end

    // Global bounded response: expiration must find the request completed.
    always @(posedge clk) begin
        if (pv && $rose(deadline_expired))
            assert (!pending);
    end
endmodule