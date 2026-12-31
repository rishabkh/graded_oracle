module vc_calendar_ingress #(
    parameter DEPTH = 5, NUM_VC = 8,
    parameter PW = $clog2(DEPTH), CW = $clog2(DEPTH+1),
    parameter SW = (NUM_VC > 1) ? $clog2(NUM_VC) : 1
) (
    input wire clk, rst_n,
    input wire s_valid, s_last,
    input wire [31:0] s_data, s_route,
    output wire s_ready,
    input wire [NUM_VC-1:0] released,
    output wire m_valid, m_last,
    output wire [31:0] m_data, m_route,
    output reg [PW-1:0] head, tail,
    output reg [CW-1:0] count,
    output reg [SW-1:0] slot,
    output reg [NUM_VC-1:0] reserved,
    output wire [DEPTH-1:0] active,
    output wire [DEPTH*32-1:0] tags
);
    reg [31:0] data [0:DEPTH-1];
    reg [31:0] route [0:DEPTH-1];
    reg [DEPTH-1:0] last;
    wire push;
    integer i;
    assign push = s_valid && s_ready;
    assign s_ready = (count < DEPTH) && (s_route < NUM_VC)
                   && (!reserved[s_route] || released[s_route]);
    assign m_valid = (count != 0) && (route[head] == slot);
    assign m_data = data[head];
    assign m_route = route[head];
    assign m_last = last[head];
    genvar e;
    generate for (e = 0; e < DEPTH; e = e + 1) begin : entries
        assign active[e] = ((e >= head) ? (e-head) : (e+DEPTH-head)) < count;
        assign tags[e*32 +: 32] = route[e];
    end endgenerate
    initial begin
        head = {PW{1'b0}}; tail = {PW{1'b0}};
        count = {CW{1'b0}}; slot = {SW{1'b0}};
        reserved = {NUM_VC{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            data[i] = 32'd0; route[i] = 32'd0; last[i] = 1'b0;
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head <= {PW{1'b0}}; tail <= {PW{1'b0}};
            count <= {CW{1'b0}}; slot <= {SW{1'b0}};
            reserved <= {NUM_VC{1'b0}};
            for (i = 0; i < DEPTH; i = i + 1) begin
                data[i] <= 32'd0; route[i] <= 32'd0; last[i] <= 1'b0;
            end
        end else begin
            count <= count + push - m_valid;
            if (count != 0)
                slot <= (slot == NUM_VC-1) ? {SW{1'b0}} : slot + 1'b1;
            for (i = 0; i < NUM_VC; i = i + 1) begin
                if (released[i]) reserved[i] <= 1'b0;
                if (push && s_route == i) reserved[i] <= 1'b1;
            end
            if (push) begin
                data[tail] <= s_data; route[tail] <= s_route; last[tail] <= s_last;
                tail <= (tail == DEPTH-1) ? {PW{1'b0}} : tail + 1'b1;
            end
            if (m_valid)
                head <= (head == DEPTH-1) ? {PW{1'b0}} : head + 1'b1;
        end
    end
endmodule

module packet_vc_demux #(
    parameter [31:0] NUM_VC = 32'd8
) (
    input  wire clk,
    input  wire rst_n,
    input  wire in_valid,
    output wire in_ready,
    input  wire [31:0] in_data,
    input  wire [31:0] in_vc,
    input  wire in_last,
    output wire [NUM_VC-32'd1:0] out_valid,
    input  wire [NUM_VC-32'd1:0] out_ready,
    output wire [NUM_VC*32'd32-32'd1:0] out_data,
    output wire [NUM_VC-32'd1:0] out_last,
    output wire [31:0] out_occupancy
);
    localparam [31:0] VC_LIMIT = NUM_VC;
    localparam INGRESS_DEPTH = 5;
    localparam QPW = $clog2(INGRESS_DEPTH), QCW = $clog2(INGRESS_DEPTH+1);
    localparam SLOT_W = (NUM_VC > 32'd1) ? $clog2(NUM_VC) : 1;

    // One independently drained, one-flit buffer per virtual channel.
    reg [NUM_VC-32'd1:0] vc_valid;
    reg [NUM_VC-32'd1:0] vc_last;
    reg [31:0] vc_data [0:NUM_VC-32'd1];
    reg [31:0] occupancy;
    reg [31:0] current_vc;

    // Q: accept a non-final header. R: accept the packet's final flit.
    // This register also preserves routing context between those events.
    reg window_open;

    wire [31:0] selected_vc;
    wire route_ok;
    wire take;
    wire [NUM_VC-32'd1:0] pop;
    wire [31:0] buffered_count;
    wire [31:0] popped_count;
    wire [31:0] valid_sum [0:NUM_VC];
    wire [31:0] pop_sum [0:NUM_VC];
    wire q_ready, q_dispatch, q_last;
    wire [31:0] q_data, q_route;
    wire [QPW-1:0] q_head, q_tail;
    wire [QCW-1:0] q_count;
    wire [SLOT_W-1:0] q_slot;
    wire [NUM_VC-32'd1:0] q_reserved;
    wire [INGRESS_DEPTH-1:0] q_active;
    wire [INGRESS_DEPTH*32-1:0] q_tags;
    vc_calendar_ingress #(.DEPTH(INGRESS_DEPTH), .NUM_VC(NUM_VC)) ingress (
        .clk(clk), .rst_n(rst_n),
        .s_valid(in_valid && route_ok), .s_last(in_last),
        .s_data(in_data), .s_route(selected_vc), .s_ready(q_ready),
        .released(pop), .m_valid(q_dispatch), .m_last(q_last),
        .m_data(q_data), .m_route(q_route),
        .head(q_head), .tail(q_tail), .count(q_count), .slot(q_slot),
        .reserved(q_reserved), .active(q_active), .tags(q_tags)
    );

    assign selected_vc = window_open ? current_vc : in_vc;
    assign route_ok = selected_vc < VC_LIMIT;
    assign in_ready = route_ok && q_ready;
    assign take = in_valid && in_ready;
    assign out_valid = vc_valid;
    assign out_last = vc_last;
    assign pop = vc_valid & out_ready;
    assign out_occupancy = occupancy;

    assign valid_sum[0] = 32'd0;
    assign pop_sum[0] = 32'd0;
    assign buffered_count = valid_sum[NUM_VC];
    assign popped_count = pop_sum[NUM_VC];

    genvar g;
    generate
        for (g = 0; g < NUM_VC; g = g + 1) begin : channels
            localparam [31:0] CHANNEL_ID = g;

            assign valid_sum[g+1] = valid_sum[g]
                                  + (vc_valid[g] ? 32'd1 : 32'd0);
            assign pop_sum[g+1] = pop_sum[g]
                                + (pop[g] ? 32'd1 : 32'd0);
            assign out_data[g*32 +: 32] = vc_data[g];

            initial begin
                vc_valid[g] = 1'b0;
                vc_last[g] = 1'b0;
                vc_data[g] = 32'd0;
            end

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    vc_valid[g] <= 1'b0;
                    vc_last[g] <= 1'b0;
                    vc_data[g] <= 32'd0;
                end else begin
                    if (pop[g])
                        vc_valid[g] <= 1'b0;
                    // Dispatch consumes an already reserved destination buffer.
                    if (q_dispatch && q_route == CHANNEL_ID) begin
                        vc_valid[g] <= 1'b1;
                        vc_last[g] <= q_last;
                        vc_data[g] <= q_data;
                    end
                end
            end
        end
    endgenerate

    initial begin
        occupancy = 32'd0;
        current_vc = 32'd0;
        window_open = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            occupancy <= 32'd0;
            current_vc <= 32'd0;
            window_open <= 1'b0;
        end else begin
            occupancy <= occupancy + (take ? 32'd1 : 32'd0)
                                     - popped_count;
            if (take) begin
                if (!window_open)
                    current_vc <= in_vc;
                window_open <= !in_last;
            end
        end
    end

    always @(posedge clk)
        if (window_open)
            assert (occupancy <= VC_LIMIT);
endmodule
