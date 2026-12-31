module instruction_flit_ingress_queue #(
    parameter integer WORD_W = 16,
    parameter integer DEPTH = 7,
    parameter integer PTR_W = $clog2(DEPTH),
    parameter integer COUNT_W = $clog2(DEPTH+1)
) (
    input  wire clk,
    input  wire ce,
    input  wire s_valid,
    output wire s_ready,
    input  wire [WORD_W-1:0] s_word, s_ticket,
    input  wire [WORD_W-1:0] s_router_x, s_router_y,
    input  wire [WORD_W-1:0] s_dest_x, s_dest_y,
    output wire m_valid,
    input  wire m_retire,
    output wire [WORD_W-1:0] m_word, m_ticket,
    output wire [WORD_W-1:0] m_router_x, m_router_y,
    output wire [WORD_W-1:0] m_dest_x, m_dest_y,
    output wire [WORD_W-1:0] m_x_ticket,
    output reg [PTR_W-1:0] rd_ptr, wr_ptr,
    output reg [COUNT_W-1:0] used,
    output wire [DEPTH*WORD_W-1:0] ticket_bank,
    output wire [DEPTH*WORD_W-1:0] router_x_bank,
    output wire [DEPTH*WORD_W-1:0] x_ticket_bank
);
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    reg [WORD_W-1:0] word_mem [0:DEPTH-1];
    reg [WORD_W-1:0] ticket_mem [0:DEPTH-1];
    reg [WORD_W-1:0] router_x_mem [0:DEPTH-1];
    reg [WORD_W-1:0] router_y_mem [0:DEPTH-1];
    reg [WORD_W-1:0] dest_x_mem [0:DEPTH-1];
    reg [WORD_W-1:0] dest_y_mem [0:DEPTH-1];
    reg [WORD_W-1:0] x_ticket_mem [0:DEPTH-1];
    integer n;

    wire push = s_valid && s_ready;
    wire pop = ce && m_valid && m_retire;
    assign s_ready = ce && (used < DEPTH);
    assign m_valid = (used != 0);
    assign m_word = word_mem[rd_ptr];
    assign m_ticket = ticket_mem[rd_ptr];
    assign m_router_x = router_x_mem[rd_ptr];
    assign m_router_y = router_y_mem[rd_ptr];
    assign m_dest_x = dest_x_mem[rd_ptr];
    assign m_dest_y = dest_y_mem[rd_ptr];
    assign m_x_ticket = x_ticket_mem[rd_ptr];

    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : export_banks
            assign ticket_bank[g*WORD_W +: WORD_W] = ticket_mem[g];
            assign router_x_bank[g*WORD_W +: WORD_W] = router_x_mem[g];
            assign x_ticket_bank[g*WORD_W +: WORD_W] = x_ticket_mem[g];
        end
    endgenerate

    initial begin
        rd_ptr = {PTR_W{1'b0}};
        wr_ptr = {PTR_W{1'b0}};
        used = {COUNT_W{1'b0}};
        for (n = 0; n < DEPTH; n = n + 1) begin
            word_mem[n] = ZERO;
            ticket_mem[n] = ZERO;
            router_x_mem[n] = ZERO;
            router_y_mem[n] = ZERO;
            dest_x_mem[n] = ZERO;
            dest_y_mem[n] = ZERO;
            x_ticket_mem[n] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (ce) begin
            if (push) begin
                word_mem[wr_ptr] <= s_word;
                ticket_mem[wr_ptr] <= s_ticket;
                router_x_mem[wr_ptr] <= s_router_x;
                router_y_mem[wr_ptr] <= s_router_y;
                dest_x_mem[wr_ptr] <= s_dest_x;
                dest_y_mem[wr_ptr] <= s_dest_y;
                x_ticket_mem[wr_ptr] <= s_ticket + s_router_x;
                wr_ptr <= (wr_ptr == PTR_W'(DEPTH-1)) ?
                          {PTR_W{1'b0}} : wr_ptr + 1'b1;
            end
            if (pop)
                rd_ptr <= (rd_ptr == PTR_W'(DEPTH-1)) ?
                          {PTR_W{1'b0}} : rd_ptr + 1'b1;
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: begin end
            endcase
        end
    end
endmodule

module instruction_flit_lookahead #(
    parameter integer WORD_W = 16,
    parameter integer QUEUE_DEPTH = 7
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
    output reg  [WORD_W-1:0]     out_header_dir,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queued_flits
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

    localparam integer Q_PTR_W = $clog2(QUEUE_DEPTH);
    wire [Q_PTR_W-1:0] q_rd, q_wr;
    wire q_valid, q_ready;
    wire [WORD_W-1:0] q_word, q_ticket;
    wire [WORD_W-1:0] q_router_x, q_router_y;
    wire [WORD_W-1:0] q_dest_x, q_dest_y;
    wire [WORD_W-1:0] q_x_ticket;
    wire [QUEUE_DEPTH*WORD_W-1:0] q_ticket_bank;
    wire [QUEUE_DEPTH*WORD_W-1:0] q_router_x_bank;
    wire [QUEUE_DEPTH*WORD_W-1:0] q_x_ticket_bank;

    instruction_flit_ingress_queue #(
        .WORD_W(WORD_W), .DEPTH(QUEUE_DEPTH)
    ) ingress_queue (
        .clk(clk), .ce(i_ce),
        .s_valid(in_valid), .s_ready(q_ready),
        .s_word(in_word), .s_ticket(in_ticket),
        .s_router_x(in_router_x), .s_router_y(in_router_y),
        .s_dest_x(in_dest_x), .s_dest_y(in_dest_y),
        .m_valid(q_valid), .m_retire(phase == P_FINISH),
        .m_word(q_word), .m_ticket(q_ticket),
        .m_router_x(q_router_x), .m_router_y(q_router_y),
        .m_dest_x(q_dest_x), .m_dest_y(q_dest_y),
        .m_x_ticket(q_x_ticket),
        .rd_ptr(q_rd), .wr_ptr(q_wr),
        .used(queued_flits),
        .ticket_bank(q_ticket_bank),
        .router_x_bank(q_router_x_bank),
        .x_ticket_bank(q_x_ticket_bank)
    );

    // Queue ownership lasts through FINISH; ARM starts the resident head.
    assign in_ready = q_ready;
    wire arm_event = i_ce && q_valid && (phase == P_IDLE);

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
                        router_x <= q_router_x;
                        router_y <= q_router_y;
                        dest_x <= q_dest_x;
                        dest_y <= q_dest_y;
                        current_dir <= route_xy(q_router_x, q_router_y,
                                                q_dest_x, q_dest_y);
                        held_word <= q_word;
                        arm_ticket <= q_ticket;
                        // Carry the ticket through coordinate-qualified stages.
                        x_ticket <= q_x_ticket;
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
                    // The ticket lane reads Y from the resident descriptor.
                    xy_ticket <= x_ticket + q_router_y;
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
