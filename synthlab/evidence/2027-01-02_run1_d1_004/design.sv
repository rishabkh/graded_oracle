module route_trace_serializer #(
    parameter integer DEPTH = 6,
    parameter integer WORD_W = 32
) (
    input wire clk,
    input wire push,
    input wire [WORD_W-1:0] data_i, channel_i, mask_i,
    output wire ready, valid, last,
    output reg [WORD_W-1:0] data_o,
    output reg [$clog2(DEPTH+1)-1:0] count,
    output reg [1:0] phase,
    output reg [DEPTH*WORD_W-1:0] words, stamps
);
    reg [WORD_W-1:0] data_mem [0:DEPTH-1];
    reg [WORD_W-1:0] channel_mem [0:DEPTH-1];
    reg [WORD_W-1:0] stamp_mem [0:DEPTH-1];
    wire accept = push && ready;
    wire pop = valid && last;
    assign ready = count < DEPTH;
    assign valid = (count != 0) && (phase != 2'd0);
    assign last = phase == 2'd3;
    integer init_index;
    initial begin
        count = 0;
        phase = 2'd0;
        for (init_index = 0; init_index < DEPTH; init_index = init_index + 1) begin
            data_mem[init_index] = 32'd0;
            channel_mem[init_index] = 32'd0;
            stamp_mem[init_index] = 32'd0;
        end
    end
    integer scan;
    always @(*) begin
        case (phase)
            2'd1: data_o = data_mem[0];
            2'd2: data_o = channel_mem[0];
            default: data_o = stamp_mem[0];
        endcase
        for (scan = 0; scan < DEPTH; scan = scan + 1) begin
            words[scan*WORD_W +: WORD_W] = data_mem[scan];
            stamps[scan*WORD_W +: WORD_W] = stamp_mem[scan];
        end
    end
    integer move_index;
    always @(posedge clk) begin
        if (phase == 2'd0) begin
            if (accept) phase <= 2'd1;
        end else if (valid) begin
            if (last) begin
                if ((count == 1) && !accept) phase <= 2'd0;
                else phase <= 2'd1;
            end else phase <= phase + 1'b1;
        end
        case ({accept, pop})
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
            default: count <= count;
        endcase
        if (pop)
            for (move_index = 0; move_index < DEPTH-1; move_index = move_index + 1) begin
                data_mem[move_index] <= data_mem[move_index+1];
                channel_mem[move_index] <= channel_mem[move_index+1];
                stamp_mem[move_index] <= stamp_mem[move_index+1];
            end
        if (accept) begin
            data_mem[count-pop] <= data_i;
            channel_mem[count-pop] <= channel_i;
            stamp_mem[count-pop] <= data_i ^ mask_i;
        end
    end
endmodule

module wormhole_route_dispatch #(
    parameter integer CHANNELS = 48,
    parameter integer WORD_W = 32,
    parameter [WORD_W-1:0] LOCAL_X = 32'd8,
    parameter [WORD_W-1:0] LOCAL_Y = 32'd8,
    parameter integer TRACE_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire                  in_head,
    input  wire                  in_tail,
    input  wire [WORD_W-1:0]     in_channel,
    input  wire [WORD_W-1:0]     in_dst_x,
    input  wire [WORD_W-1:0]     in_dst_y,
    input  wire [WORD_W-1:0]     in_data,
    output reg                   out_valid,
    input  wire                  out_ready,
    output reg                   out_tail,
    output reg  [WORD_W-1:0]     out_data,
    output wire [WORD_W-1:0]     out_channel,
    output wire [WORD_W-1:0]     out_port,
    output reg  [WORD_W-1:0]     out_mask,
    output wire                  east_reserved,
    output wire                  west_grant,
    output wire [WORD_W-1:0]      trace_data,
    output wire                  trace_valid, trace_last,
    output wire [$clog2(TRACE_DEPTH+1)-1:0] trace_count,
    output wire [1:0]             trace_phase,
    output wire [TRACE_DEPTH*WORD_W-1:0] trace_words,
    output wire [TRACE_DEPTH*WORD_W-1:0] trace_stamps
);
    localparam [WORD_W-1:0] PORT_LOCAL = 32'd0;
    localparam [WORD_W-1:0] PORT_EAST  = 32'd1;
    localparam [WORD_W-1:0] PORT_WEST  = 32'd2;
    localparam [WORD_W-1:0] PORT_NORTH = 32'd3;
    localparam [WORD_W-1:0] PORT_SOUTH = 32'd4;
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};

    // A retained route word for each input channel.
    reg [WORD_W-1:0] route_table [0:CHANNELS-1];
    reg [WORD_W-1:0] active_channel;

    // Route computation, switch request, and held packet allocation.
    reg [WORD_W-1:0] route_code;
    reg [WORD_W-1:0] request_mask;
    reg [WORD_W-1:0] allocation_mask;

    // Q: accepted head. R: delivered tail. A missing tail leaves it armed.
    reg window_open;
    reg past_valid;

    wire [WORD_W-1:0] computed_route =
        (in_dst_x > LOCAL_X) ? PORT_EAST  :
        (in_dst_x < LOCAL_X) ? PORT_WEST  :
        (in_dst_y > LOCAL_Y) ? PORT_NORTH :
        (in_dst_y < LOCAL_Y) ? PORT_SOUTH : PORT_LOCAL;

    // This serialized allocator permits one open wormhole packet.
    // Other channels and premature heads receive back-pressure.
    wire trace_ready;
    assign in_ready = !out_valid && trace_ready && (in_channel < CHANNELS) &&
        ((!window_open && in_head && (trace_count == 0)) ||
         (window_open && !in_head && (in_channel == active_channel)));

    wire take_input  = in_valid && in_ready;
    wire take_output = out_valid && out_ready;

    route_trace_serializer #(.DEPTH(TRACE_DEPTH), .WORD_W(WORD_W))
        trace_fifo (
            .clk(clk), .push(take_input),
            .data_i(in_data), .channel_i(in_channel),
            .mask_i(in_head ? (ONE << computed_route) : allocation_mask),
            .ready(trace_ready), .valid(trace_valid), .last(trace_last),
            .data_o(trace_data), .count(trace_count), .phase(trace_phase),
            .words(trace_words), .stamps(trace_stamps)
        );

    assign out_channel = active_channel;
    assign out_port = route_table[active_channel];
    assign east_reserved = window_open && (out_port == PORT_EAST);
    assign west_grant = out_valid && out_mask[PORT_WEST];

    integer init_index;
    initial begin
        active_channel = 32'd0;
        route_code = PORT_LOCAL;
        request_mask = ONE << PORT_LOCAL;
        allocation_mask = ONE << PORT_LOCAL;
        out_mask = ONE << PORT_LOCAL;
        out_data = 32'd0;
        out_tail = 1'b0;
        out_valid = 1'b0;
        window_open = 1'b0;
        past_valid = 1'b0;
        for (init_index = 32'd0; init_index < CHANNELS;
             init_index = init_index + 32'd1)
            route_table[init_index] = PORT_LOCAL;
    end

    always @(posedge clk) begin
        // No transaction means every design register holds its value.
        if (take_input || take_output)
            past_valid <= 1'b1;

        if (take_output) begin
            out_valid <= 1'b0;
            if (out_tail)
                window_open <= 1'b0;
        end

        if (take_input) begin
            // Every accepted flit becomes valid without further input.
            out_valid <= 1'b1;
            out_data <= in_data;
            out_tail <= in_tail;

            if (in_head) begin
                window_open <= 1'b1;
                active_channel <= in_channel;
                route_table[in_channel] <= computed_route;
                route_code <= computed_route;
                request_mask <= ONE << computed_route;
                allocation_mask <= ONE << computed_route;
                out_mask <= ONE << computed_route;
            end else begin
                // Body and tail flits reuse the packet's held allocation.
                out_mask <= allocation_mask;
            end
        end
    end

    // An east reservation and a west dispatch must never coincide
    // when a new output flit appears during the packet window.
    always @(posedge clk)
        if (past_valid && window_open && $rose(out_valid))
            assert (!(east_reserved && west_grant));

    // A trace record starts with a watermark for the retained packet route.
    always @(posedge clk)
        if (past_valid && trace_valid && (trace_phase == 2'd1))
            assert ((trace_stamps[0 +: WORD_W] ^ trace_words[0 +: WORD_W]) ==
                    (ONE << out_port));
endmodule
