module elevator_landing_interlock16 #(
    parameter integer FLOORS = 2,
    parameter [15:0] TRAVEL_TICKS = 16'd7,
parameter [15:0] ENCODER_OFFSET = 16'h6d39,
parameter integer PLAN_DEPTH = 5
) (
    input  wire clk,
    input  wire i_ce,
    input  wire [FLOORS-1:0] calls,
    output reg  [15:0] current_floor,
    output reg  direction,
    output reg  [FLOORS-1:0] pending,
    output reg  door_open,
output reg  motor_on,
output wire plan_ready,
output reg  target_valid,
output reg  [15:0] target_mark,
output wire [$clog2(PLAN_DEPTH + 2)-1:0] target_held
);
    // Configuration: 2 <= FLOORS <= 16 and TRAVEL_TICKS >= 1.
    // Calls are coalescing hall-button demands, not queued data words.
    // Every high bit sampled on an enabled edge is retained until its
    // floor receives an open door. Repeated calls may share that service.
    // With i_ce low, every state register holds its value.
    localparam [15:0] LAST_FLOOR = FLOORS - 16'd1;
    localparam integer PLAN_AW = $clog2(PLAN_DEPTH);

    // Prepare absolute encoder commands ahead of motor dispatch.
    reg [15:0] plan_mem [0:PLAN_DEPTH-1];
    reg [15:0] next_target;
    reg [PLAN_AW:0] plan_rd;
    reg [PLAN_AW:0] plan_wr;
    wire plan_empty;
    wire plan_full;
    wire [PLAN_AW:0] plan_span;
    wire plan_offer;
    wire plan_push;
    wire target_load;
    wire target_retire;
    integer plan_i;

    reg armed;
    reg [15:0] drive_ticks;
    reg [15:0] landing_ticks;
    reg [15:0] stop_mark;
    reg [15:0] landing_mark;
    reg [15:0] remaining;

    wire [FLOORS-1:0] requested;
    wire [FLOORS-1:0] floor_mask;
    wire here_call;
    wire elsewhere_call;
    wire depart;
    wire landing_contact;
    wire open_event;
    wire [15:0] next_floor;

    assign requested = pending | calls;
    assign floor_mask = {{(FLOORS-1){1'b0}}, 1'b1} << current_floor;
    assign here_call = |(requested & floor_mask);
    assign elsewhere_call = |(requested & ~floor_mask);

    assign plan_empty = (plan_wr == plan_rd);
    assign plan_full =
        (plan_wr[PLAN_AW-1:0] == plan_rd[PLAN_AW-1:0]) &&
        (plan_wr[PLAN_AW] != plan_rd[PLAN_AW]);
    assign plan_span =
        (plan_wr[PLAN_AW] == plan_rd[PLAN_AW])
        ? ({1'b0, plan_wr[PLAN_AW-1:0]} -
           {1'b0, plan_rd[PLAN_AW-1:0]})
        : (PLAN_DEPTH + {1'b0, plan_wr[PLAN_AW-1:0]} -
           {1'b0, plan_rd[PLAN_AW-1:0]});
    assign plan_offer = 1'b1;
    assign plan_ready = i_ce && !plan_full;
    assign plan_push = plan_offer && plan_ready;
    assign target_retire =
        i_ce && motor_on && (remaining == 16'd1);
    assign target_load =
        i_ce && !plan_empty && (!target_valid || target_retire);
    assign target_held = plan_span + target_valid;

    // An open door services the current floor before departure. Otherwise,
    // a current-floor call gets one enabled cycle of open-door service.
    assign depart = !motor_on && elsewhere_call &&
                    (door_open || !here_call) && target_valid;

    // Independent landing and motor-stop mechanisms use separate state.
    assign landing_contact =
        ((landing_ticks + 16'd1) == landing_mark);
    assign open_event = (motor_on && landing_contact) ||
                        (!motor_on && !door_open && here_call);
    assign next_floor = direction ? (current_floor + 16'd1)
                                  : (current_floor - 16'd1);

    initial begin
        current_floor = 16'd0;
        direction = 1'b1;
        pending = {FLOORS{1'b0}};
        door_open = 1'b0;
        motor_on = 1'b0;
        armed = 1'b0;
        drive_ticks = 16'd0;
        landing_ticks = ENCODER_OFFSET;
        stop_mark = 16'd0;
        landing_mark = ENCODER_OFFSET;
        remaining = 16'd0;
        plan_rd = {(PLAN_AW+1){1'b0}};
        plan_wr = {(PLAN_AW+1){1'b0}};
        next_target = ENCODER_OFFSET + TRAVEL_TICKS;
        target_mark = 16'd0;
        target_valid = 1'b0;
        for (plan_i = 0; plan_i < PLAN_DEPTH; plan_i = plan_i + 1) begin
            plan_mem[plan_i] = 16'd0;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (plan_push) begin
                plan_mem[plan_wr[PLAN_AW-1:0]] <= next_target;
                next_target <= next_target + TRAVEL_TICKS;
                if (plan_wr[PLAN_AW-1:0] == PLAN_DEPTH - 1) begin
                    plan_wr[PLAN_AW-1:0] <= {PLAN_AW{1'b0}};
                    plan_wr[PLAN_AW] <= !plan_wr[PLAN_AW];
                end else begin
                    plan_wr <= plan_wr + 1'b1;
                end
            end

            // Keep the presented command stable until its landing completes.
            if (target_load) begin
                target_mark <= plan_mem[plan_rd[PLAN_AW-1:0]];
                target_valid <= 1'b1;
                if (plan_rd[PLAN_AW-1:0] == PLAN_DEPTH - 1) begin
                    plan_rd[PLAN_AW-1:0] <= {PLAN_AW{1'b0}};
                    plan_rd[PLAN_AW] <= !plan_rd[PLAN_AW];
                end else begin
                    plan_rd <= plan_rd + 1'b1;
                end
            end else if (target_retire) begin
                target_valid <= 1'b0;
            end
        end
    end

    always @(*) begin
        if (motor_on)
            assert (target_valid && (target_mark == landing_mark));
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pending <= requested;

            // Q is the first door-opening command; the scope never disarms.
            if (open_event)
                armed <= 1'b1;

            if (motor_on) begin
                drive_ticks <= drive_ticks + 16'd1;
                landing_ticks <= landing_ticks + 16'd1;
                remaining <= remaining - 16'd1;

                // Motor stopping uses the remaining-distance counter.
                motor_on <= (remaining != 16'd1);
                // Door opening instead uses the landing encoder target.
                door_open <= landing_contact;

                if (remaining == 16'd1)
                    current_floor <= next_floor;
            end else begin
                door_open <= 1'b0;

                if (door_open || here_call)
                    pending <= requested & ~floor_mask;

                if (depart) begin
                    motor_on <= 1'b1;
                    remaining <= TRAVEL_TICKS;
                    stop_mark <= drive_ticks + TRAVEL_TICKS;
                    landing_mark <= landing_ticks + TRAVEL_TICKS;

                    // Sweep between endpoints, stopping at each landing.
                    if (current_floor == 16'd0)
                        direction <= 1'b1;
                    else if (current_floor == LAST_FLOOR)
                        direction <= 1'b0;
                end else if (!door_open && here_call) begin
                    door_open <= 1'b1;
                end
            end
        end
    end

    always @(*) begin
        if (armed)
            assert (!(door_open && motor_on));
    end
endmodule
