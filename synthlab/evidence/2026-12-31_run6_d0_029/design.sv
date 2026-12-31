module instruction_flit_lookahead #(
    parameter integer WORD_W = 16
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_word,
    input  wire [WORD_W-1:0]     in_ticket,
    input  wire [WORD_W-1:0]     in_router_x,
    input  wire [WORD_W-1:0]     in_router_y,
    input  wire [WORD_W-1:0]     in_dest_x,
    input  wire [WORD_W-1:0]     in_dest_y,
    output wire                  out_valid,
    output wire [WORD_W-1:0]     out_port,
    output reg  [WORD_W-1:0]     out_word,
    output reg  [WORD_W-1:0]     out_ticket,
    output reg  [WORD_W-1:0]     out_header_x,
    output reg  [WORD_W-1:0]     out_header_y,
    output reg  [WORD_W-1:0]     out_header_dir
);
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    localparam [WORD_W-1:0] ONE  = WORD_W'(1);

    localparam [WORD_W-1:0] P_IDLE    = WORD_W'(0);
    localparam [WORD_W-1:0] P_ARMED   = WORD_W'(1);
    localparam [WORD_W-1:0] P_STARTED = WORD_W'(2);
    localparam [WORD_W-1:0] P_HEADER  = WORD_W'(3);
    localparam [WORD_W-1:0] P_FINISH  = WORD_W'(4);

    localparam [WORD_W-1:0] H_IDLE    = WORD_W'(0);
    localparam [WORD_W-1:0] H_ARMED   = WORD_W'(1);
    localparam [WORD_W-1:0] H_STARTED = WORD_W'(2);
    localparam [WORD_W-1:0] H_BAD     = WORD_W'(3);

    localparam [WORD_W-1:0] D_LOCAL = WORD_W'(0);
    localparam [WORD_W-1:0] D_EAST  = WORD_W'(1);
    localparam [WORD_W-1:0] D_WEST  = WORD_W'(2);
    localparam [WORD_W-1:0] D_NORTH = WORD_W'(3);
    localparam [WORD_W-1:0] D_SOUTH = WORD_W'(4);

    reg [WORD_W-1:0] phase, order_state;
    reg scope_window;
    reg [WORD_W-1:0] router_x, router_y, dest_x, dest_y;
    reg [WORD_W-1:0] current_dir, next_x, next_y, next_dir;
    reg [WORD_W-1:0] held_word;
    reg [WORD_W-1:0] arm_ticket, x_ticket, xy_ticket, decoded_ticket;

    function automatic [WORD_W-1:0] route_xy;
        input [WORD_W-1:0] x;
        input [WORD_W-1:0] y;
        input [WORD_W-1:0] dx;
        input [WORD_W-1:0] dy;
        begin
            if      (dx > x) route_xy = D_EAST;
            else if (dx < x) route_xy = D_WEST;
            else if (dy > y) route_xy = D_NORTH;
            else if (dy < y) route_xy = D_SOUTH;
            else             route_xy = D_LOCAL;
        end
    endfunction

    wire [WORD_W-1:0] moved_x =
        (current_dir == D_EAST) ? router_x + ONE :
        (current_dir == D_WEST) ? router_x - ONE : router_x;
    wire [WORD_W-1:0] moved_y =
        (current_dir == D_NORTH) ? router_y + ONE :
        (current_dir == D_SOUTH) ? router_y - ONE : router_y;

    // Exactly one flit may be outstanding. The input supplies back-pressure.
    assign in_ready = i_ce && (phase == P_IDLE);
    wire arm_event = in_valid && in_ready;

    // The output sink is always ready: out_valid is a transfer strobe.
    // Disabling the unit suppresses transfers and freezes every register.
    assign out_valid = i_ce && (phase == P_FINISH);
    assign out_port = current_dir;

    initial begin
        phase = P_IDLE;
        order_state = H_IDLE;
        scope_window = 1'b0;
        router_x = ZERO;
        router_y = ZERO;
        dest_x = ZERO;
        dest_y = ZERO;
        current_dir = D_LOCAL;
        next_x = ZERO;
        next_y = ZERO;
        next_dir = D_LOCAL;
        held_word = ZERO;
        arm_ticket = ZERO;
        x_ticket = ZERO;
        xy_ticket = ZERO;
        decoded_ticket = ZERO;
        out_word = ZERO;
        out_ticket = ZERO;
        out_header_x = ZERO;
        out_header_y = ZERO;
        out_header_dir = D_LOCAL;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (phase)
                P_IDLE: begin
                    if (arm_event) begin
                        // ARM, and scope event Q: latch the current router.
                        router_x <= in_router_x;
                        router_y <= in_router_y;
                        dest_x <= in_dest_x;
                        dest_y <= in_dest_y;
                        current_dir <= route_xy(in_router_x, in_router_y,
                                                in_dest_x, in_dest_y);
                        held_word <= in_word;
                        arm_ticket <= in_ticket;
                        // Carry the ticket through coordinate-qualified stages.
                        x_ticket <= in_ticket + in_router_x;
                        order_state <= (order_state == H_IDLE) ? H_ARMED : H_BAD;
                        scope_window <= 1'b1;
                        phase <= P_ARMED;
                    end
                end
                P_ARMED: begin
                    // START: compute and register the next router and its port.
                    next_x <= moved_x;
                    next_y <= moved_y;
                    next_dir <= route_xy(moved_x, moved_y, dest_x, dest_y);
                    xy_ticket <= x_ticket + router_y;
                    order_state <= (order_state == H_ARMED) ? H_STARTED : H_BAD;
                    phase <= P_STARTED;
                end
                P_STARTED: begin
                    // Prepare the lookahead header and recover its ticket.
                    out_header_x <= next_x;
                    out_header_y <= next_y;
                    out_header_dir <= next_dir;
                    decoded_ticket <= xy_ticket - router_x - router_y;
                    phase <= P_HEADER;
                end
                P_HEADER: begin
                    out_ticket <= decoded_ticket;
                    out_word <= held_word;
                    phase <= P_FINISH;
                end
                P_FINISH: begin
                    // FINISH transfers to the always-ready sink: scope event R.
                    scope_window <= 1'b0;
                    order_state <= (order_state == H_STARTED) ? H_IDLE : H_BAD;
                    phase <= P_IDLE;
                end
                default: begin
                    phase <= P_IDLE;
                    order_state <= H_IDLE;
                    scope_window <= 1'b0;
                end
            endcase
        end
    end

    // Keyed chain precedence, between accepted ARM and transferred FINISH:
    // START requires prior ARM; FINISH requires that transaction's START.
    always @(*) begin
        if (scope_window)
            assert (
                ((phase != P_STARTED) ||
                 ((order_state == H_STARTED) &&
                  ((xy_ticket - router_x - router_y) == arm_ticket))) &&
                ((phase != P_FINISH) ||
                 ((order_state == H_STARTED) &&
                  (out_ticket == arm_ticket)))
            );
    end
endmodule
