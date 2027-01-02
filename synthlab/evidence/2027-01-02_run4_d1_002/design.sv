module axi_region_ingress_queue #(
    parameter integer WORD_W = 32'd32,
    parameter integer DEPTH = 32'd8
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_in_valid,
    output wire o_in_ready,
    input  wire [WORD_W-1:0] i_in_addr,
    output wire o_out_valid,
    input  wire i_out_ready,
    output wire [WORD_W-1:0] o_out_addr,
    output wire [WORD_W-1:0] o_out_ticket,
    output wire [WORD_W-1:0] o_accepted,
    output wire [$clog2(DEPTH+1)-1:0] o_count,
    output wire [$clog2(DEPTH+1)-1:0] o_space,
    output wire [$clog2(DEPTH)-1:0] o_read,
    output wire [$clog2(DEPTH)-1:0] o_write,
    output reg [DEPTH*WORD_W-1:0] o_tickets
);
    localparam integer PTR_W = $clog2(DEPTH);
    localparam integer COUNT_W = $clog2(DEPTH+1);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam [PTR_W-1:0] LAST = DEPTH-1;

    reg [WORD_W-1:0] addr_mem [0:DEPTH-1];
    reg [WORD_W-1:0] ticket_mem [0:DEPTH-1];
    reg [PTR_W-1:0] rd_pos;
    reg [PTR_W-1:0] wr_pos;
    reg [COUNT_W-1:0] used;
    reg [WORD_W-1:0] accepted;

    wire push;
    wire pop;
    assign o_out_valid = (used != {COUNT_W{1'b0}});
    assign pop = i_ce && o_out_valid && i_out_ready;
    assign o_in_ready = i_ce && ((used < CAPACITY) || pop);
    assign push = i_in_valid && o_in_ready;
    assign o_out_addr = addr_mem[rd_pos];
    assign o_out_ticket = ticket_mem[rd_pos];
    assign o_accepted = accepted;
    assign o_count = used;
    assign o_space = CAPACITY - used;
    assign o_read = rd_pos;
    assign o_write = wr_pos;

    integer peek_index;
    always @(*) begin
        for (peek_index = 32'd0; peek_index < DEPTH;
             peek_index = peek_index + 32'd1)
            o_tickets[peek_index*WORD_W +: WORD_W]
                = ticket_mem[peek_index];
    end

    integer init_slot;
    initial begin
        rd_pos = {PTR_W{1'b0}};
        wr_pos = {PTR_W{1'b0}};
        used = {COUNT_W{1'b0}};
        accepted = ZERO;
        for (init_slot = 32'd0; init_slot < DEPTH;
             init_slot = init_slot + 32'd1) begin
            addr_mem[init_slot] = ZERO;
            ticket_mem[init_slot] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case ({push, pop})
                2'b10: used <= used + {{(COUNT_W-1){1'b0}}, 1'b1};
                2'b01: used <= used - {{(COUNT_W-1){1'b0}}, 1'b1};
                default: used <= used;
            endcase
            if (push) begin
                addr_mem[wr_pos] <= i_in_addr;
                ticket_mem[wr_pos] <= accepted + ONE;
                accepted <= accepted + ONE;
                if (wr_pos == LAST)
                    wr_pos <= {PTR_W{1'b0}};
                else
                    wr_pos <= wr_pos + {{(PTR_W-1){1'b0}}, 1'b1};
            end
            if (pop) begin
                if (rd_pos == LAST)
                    rd_pos <= {PTR_W{1'b0}};
                else
                    rd_pos <= rd_pos + {{(PTR_W-1){1'b0}}, 1'b1};
            end
        end
    end
endmodule

module axi_region_chain_decoder #(
    parameter integer WORD_W = 32'd32,
    parameter integer REGIONS = 32'd16,
    parameter integer REQUEST_DEPTH = 32'd8
) (
    input  wire                 clk,
    input  wire                 i_ce,

    input  wire                 i_cfg_valid,
    output wire                 o_cfg_ready,
    input  wire [WORD_W-1:0]    i_cfg_index,
    input  wire                 i_cfg_enable,
    input  wire [WORD_W-1:0]    i_cfg_base,
    input  wire [WORD_W-1:0]    i_cfg_limit,
    output wire [WORD_W-1:0]    o_region_count,
    output wire [$clog2(REQUEST_DEPTH+1)-1:0] o_pending_count,
    output wire [$clog2(REQUEST_DEPTH+1)-1:0] o_request_space,
    output wire [WORD_W-1:0]    o_ingress_ticket,

    input  wire                 i_arvalid,
    output wire                 o_arready,
    input  wire [WORD_W-1:0]    i_araddr,

    output reg  [REGIONS-1:0]   o_target_valid,
    input  wire [REGIONS-1:0]   i_target_ready,
    output wire [WORD_W-1:0]    o_target_addr,
    output wire [WORD_W-1:0]    o_target_ticket,

    output wire                 o_error_valid,
    input  wire                 i_error_ready,
    output wire                 o_finish,
    output wire [WORD_W-1:0]    o_finish_ticket
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] REGION_WORD = REGIONS;
    localparam [1:0] PH_IDLE  = 2'b00;
    localparam [1:0] PH_ARM   = 2'b01;
    localparam [1:0] PH_ROUTE = 2'b10;
    localparam [1:0] PH_DONE  = 2'b11;
    localparam integer REQUEST_PTR_W = $clog2(REQUEST_DEPTH);
    localparam integer REQUEST_COUNT_W = $clog2(REQUEST_DEPTH+1);

    // Inclusive address windows; the lowest numbered matching region wins.
    reg [WORD_W-1:0] region_base  [0:REGIONS-1];
    reg [WORD_W-1:0] region_limit [0:REGIONS-1];
    reg [REGIONS-1:0] region_valid;
    reg [WORD_W-1:0] region_count;

    reg [1:0] phase;
    reg [WORD_W-1:0] armed_addr;
    reg [WORD_W-1:0] route_addr;
    reg [WORD_W-1:0] route_port;
    reg route_error;

    // Serial transaction tickets count arm, start, and finish events modulo
    // the word size. Only one address transaction may be outstanding.
    reg [WORD_W-1:0] arm_count;
    reg [WORD_W-1:0] start_count;
    reg [WORD_W-1:0] finish_count;
    reg [WORD_W-1:0] route_ticket;
    reg [WORD_W-1:0] completed_ticket;
    reg pv;

    wire q_in_ready;
    wire q_valid;
    wire q_ready;
    wire q_take;
    wire ingress_permitted;
    wire [WORD_W-1:0] q_addr;
    wire [WORD_W-1:0] q_ticket;
    wire [WORD_W-1:0] q_accepted;
    wire [REQUEST_COUNT_W-1:0] q_count;
    wire [REQUEST_PTR_W-1:0] q_read;
    wire [REQUEST_PTR_W-1:0] q_write;
    wire [REQUEST_DEPTH*WORD_W-1:0] q_tickets;

    // A configuration write drains earlier requests before changing the map.
    // Its acceptance may coincide with the first request using the new map.
    assign ingress_permitted = !i_cfg_valid || o_cfg_ready;
    assign q_ready = i_ce && (phase == PH_IDLE);
    assign q_take = q_valid && q_ready;
    assign o_pending_count = q_count;
    assign o_ingress_ticket = q_accepted;

    axi_region_ingress_queue #(
        .WORD_W(WORD_W),
        .DEPTH(REQUEST_DEPTH)
    ) ingress_queue (
        .clk(clk),
        .i_ce(i_ce),
        .i_in_valid(i_arvalid && ingress_permitted),
        .o_in_ready(q_in_ready),
        .i_in_addr(i_araddr),
        .o_out_valid(q_valid),
        .i_out_ready(q_ready),
        .o_out_addr(q_addr),
        .o_out_ticket(q_ticket),
        .o_accepted(q_accepted),
        .o_count(q_count),
        .o_space(o_request_space),
        .o_read(q_read),
        .o_write(q_write),
        .o_tickets(q_tickets)
    );

    integer init_index;
    initial begin
        region_valid = {REGIONS{1'b0}};
        region_count = ZERO;
        phase = PH_IDLE;
        armed_addr = ZERO;
        route_addr = ZERO;
        route_port = ZERO;
        route_error = 1'b0;
        arm_count = ZERO;
        start_count = ZERO;
        finish_count = ZERO;
        route_ticket = ZERO;
        completed_ticket = ZERO;
        pv = 1'b0;
        for (init_index = 32'd0; init_index < REGIONS;
             init_index = init_index + 32'd1) begin
            region_base[init_index] = ZERO;
            region_limit[init_index] = ZERO;
        end
    end

    // Shared-enable interface: all ready/valid transfers occur on enabled
    // cycles. Configuration is backpressured throughout an active request.
    assign o_cfg_ready = i_ce && (phase == PH_IDLE) && !q_valid
                       && (i_cfg_index < REGION_WORD);
    assign o_arready = q_in_ready && ingress_permitted;
    assign o_region_count = region_count;

    reg decode_hit;
    reg [WORD_W-1:0] decode_port;
    integer scan_index;
    always @(*) begin
        decode_hit = 1'b0;
        decode_port = ZERO;
        for (scan_index = 32'd0; scan_index < REGIONS;
             scan_index = scan_index + 32'd1) begin
            if (!decode_hit && region_valid[scan_index]
                && (armed_addr >= region_base[scan_index])
                && (armed_addr <= region_limit[scan_index])) begin
                decode_hit = 1'b1;
                decode_port = scan_index;
            end
        end
    end

    // The address bus is broadcast; the one-hot valid selects its target.
    // A miss is delivered through a separate, backpressured error channel.
    always @(*) begin
        o_target_valid = {REGIONS{1'b0}};
        if (i_ce && (phase == PH_ROUTE) && !route_error
            && (route_port < REGION_WORD))
            o_target_valid[route_port] = 1'b1;
    end
    assign o_target_addr = route_addr;
    assign o_target_ticket = route_ticket;
    assign o_error_valid = i_ce && (phase == PH_ROUTE) && route_error;
    assign o_finish = (phase == PH_DONE);
    assign o_finish_ticket = completed_ticket;

    wire selected_ready;
    assign selected_ready = route_error ? i_error_ready
                          : ((route_port < REGION_WORD)
                             ? i_target_ready[route_port] : 1'b0);

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            case (phase)
                PH_IDLE: begin
                    if (i_cfg_valid && o_cfg_ready) begin
                        region_base[i_cfg_index] <= i_cfg_base;
                        region_limit[i_cfg_index] <= i_cfg_limit;
                        region_valid[i_cfg_index] <= i_cfg_enable;
                        if (i_cfg_enable && !region_valid[i_cfg_index])
                            region_count <= region_count + ONE;
                        else if (!i_cfg_enable && region_valid[i_cfg_index])
                            region_count <= region_count - ONE;
                    end else if (q_take) begin
                        armed_addr <= q_addr;
                        arm_count <= q_ticket;
                        phase <= PH_ARM;
                    end
                end
                PH_ARM: begin
                    // Start autonomously; no new request or ready is needed.
                    route_addr <= armed_addr;
                    route_port <= decode_port;
                    route_error <= !decode_hit;
                    route_ticket <= arm_count;
                    start_count <= start_count + ONE;
                    phase <= PH_ROUTE;
                end
                PH_ROUTE: begin
                    if (selected_ready) begin
                        completed_ticket <= route_ticket;
                        finish_count <= finish_count + ONE;
                        phase <= PH_DONE;
                    end
                end
                PH_DONE: begin
                    phase <= PH_IDLE;
                end
            endcase
        end
    end

    // Check-only combinational views. Storage management uses region_count,
    // which is updated incrementally, never a population reduction.
    reg [WORD_W-1:0] valid_population;
    reg [WORD_W-1:0] target_population;
    integer sum_index;
    always @(*) begin
        valid_population = ZERO;
        target_population = ZERO;
        for (sum_index = 32'd0; sum_index < REGIONS;
             sum_index = sum_index + 32'd1) begin
            valid_population = valid_population
                + {{(WORD_W-1){1'b0}}, region_valid[sum_index]};
            target_population = target_population
                + {{(WORD_W-1){1'b0}}, o_target_valid[sum_index]};
        end
    end

    // Global chain precedence: each rising finish must identify both the
    // request that was armed and the route that was subsequently started.
    always @(posedge clk)
        if (pv && $rose(o_finish))
            assert ((completed_ticket == arm_count)
                 && (completed_ticket == start_count));

    // Each queued descriptor must continue the decoder's serial ticket chain.
    always @(posedge clk)
        if (pv && q_take)
            assert (q_ticket == arm_count + ONE);
endmodule
