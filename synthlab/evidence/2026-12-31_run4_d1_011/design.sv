module diagnostic_vc_table #(
    parameter integer VC_COUNT = 2,
    parameter integer PORT_COUNT = 2,
parameter integer DATA_WIDTH = 16,
parameter integer QUEUE_DEPTH = 4
) (
    input  wire                           clk,
    input  wire                           i_ce,
    input  wire                           scope_begin,
    input  wire                           scope_end,

    input  wire [VC_COUNT-1:0]            in_valid,
    output wire [VC_COUNT-1:0]            in_ready,
    input  wire [VC_COUNT*16-1:0]         in_route,
    input  wire [VC_COUNT*DATA_WIDTH-1:0] in_data,

    output wire [VC_COUNT-1:0]            out_valid,
    input  wire [VC_COUNT-1:0]            out_ready,
    output wire [VC_COUNT*16-1:0]         out_port,
    output wire [VC_COUNT*16-1:0]         out_vc,
output wire [VC_COUNT*DATA_WIDTH-1:0] out_data,
output wire [VC_COUNT*16-1:0]         out_route,
output wire [VC_COUNT*($clog2(QUEUE_DEPTH)+2)-1:0] pending_count
);
    // Supported configuration: 2 <= VC_COUNT <= 16,
    // 1 <= PORT_COUNT <= 16, and DATA_WIDTH >= 1.
    // All external array ports are flattened packed vectors.
    // Entry e occupies the slice starting at e times its field width.
    // Transfers and all state updates use the common clock enable.
    localparam [15:0] PORT_MODULUS = PORT_COUNT;
    localparam [1:0] VC_IDLE    = 2'd0;
    localparam [1:0] VC_ROUTING = 2'd1;
    localparam [1:0] VC_WAITING = 2'd2;
    localparam [1:0] VC_ACTIVE  = 2'd3;

// QUEUE_DEPTH is a power of two; each VC has an independent queue.
localparam integer QUEUE_INDEX_BITS = $clog2(QUEUE_DEPTH);
localparam integer QUEUE_PTR_BITS = QUEUE_INDEX_BITS + 1;
localparam [QUEUE_PTR_BITS-1:0] QUEUE_WRAP = QUEUE_DEPTH;
reg [15:0] queue_route [0:VC_COUNT-1][0:QUEUE_DEPTH-1];
reg [15:0] queue_port [0:VC_COUNT-1][0:QUEUE_DEPTH-1];
reg [DATA_WIDTH-1:0] queue_data [0:VC_COUNT-1][0:QUEUE_DEPTH-1];
reg [QUEUE_PTR_BITS-1:0] queue_rd [0:VC_COUNT-1];
reg [QUEUE_PTR_BITS-1:0] queue_wr [0:VC_COUNT-1];
wire [QUEUE_PTR_BITS-1:0] queue_level [0:VC_COUNT-1];
wire [VC_COUNT-1:0] queue_empty, queue_full;
wire [VC_COUNT-1:0] queue_push, queue_pop, launch;
reg [VC_COUNT-1:0] prefetch_valid;
reg [15:0] prefetch_route [0:VC_COUNT-1], prefetch_port [0:VC_COUNT-1];
reg [DATA_WIDTH-1:0] prefetch_data [0:VC_COUNT-1];
reg [15:0] target_port [0:VC_COUNT-1];
wire [QUEUE_PTR_BITS:0] pending_words [0:VC_COUNT-1];

    reg [1:0] vc_state [0:VC_COUNT-1];
    reg [15:0] deadline [0:VC_COUNT-1];
    reg [15:0] route_header [0:VC_COUNT-1];
    reg [15:0] computed_port [0:VC_COUNT-1];
    reg [15:0] assigned_vc [0:VC_COUNT-1];
    reg [DATA_WIDTH-1:0] payload [0:VC_COUNT-1];
    reg window;

    initial window = 1'b0;

    always @(posedge clk) begin
        if (i_ce) begin
            if (scope_end)
                window <= 1'b0;
            else if (scope_begin)
                window <= 1'b1;
        end
    end

    genvar entry;
    generate
        for (entry = 0; entry < VC_COUNT; entry = entry + 1) begin : vc_entry
            localparam [15:0] DEDICATED_VC = entry;
integer slot;

            initial begin
                vc_state[entry] = VC_IDLE;
                deadline[entry] = 16'd0;
                route_header[entry] = 16'd0;
                computed_port[entry] = 16'd0;
                assigned_vc[entry] = 16'd0;
                payload[entry] = {DATA_WIDTH{1'b0}};
queue_rd[entry] = {QUEUE_PTR_BITS{1'b0}};
queue_wr[entry] = {QUEUE_PTR_BITS{1'b0}};
prefetch_valid[entry] = 1'b0;
prefetch_route[entry] = 16'd0;
prefetch_port[entry] = 16'd0;
prefetch_data[entry] = {DATA_WIDTH{1'b0}};
target_port[entry] = 16'd0;
for (slot = 0; slot < QUEUE_DEPTH; slot = slot + 1) begin
    queue_route[entry][slot] = 16'd0;
    queue_port[entry][slot] = 16'd0;
    queue_data[entry][slot] = {DATA_WIDTH{1'b0}};
end
            end

assign queue_empty[entry] = (queue_wr[entry] == queue_rd[entry]);
assign queue_full[entry] =
    (queue_wr[entry] == (queue_rd[entry] ^ QUEUE_WRAP));
assign queue_level[entry] = queue_wr[entry] - queue_rd[entry];
assign queue_push[entry] = in_valid[entry] && in_ready[entry];
assign launch[entry] = i_ce && prefetch_valid[entry]
                     && (vc_state[entry] == VC_IDLE);
assign queue_pop[entry] = i_ce && !queue_empty[entry]
                        && (!prefetch_valid[entry] || launch[entry]);
assign in_ready[entry] = i_ce && !queue_full[entry];
            assign out_valid[entry] = i_ce
                                    && (vc_state[entry] == VC_ACTIVE);
            assign out_port[entry*16 +: 16] = computed_port[entry];
            assign out_vc[entry*16 +: 16] = assigned_vc[entry];
            assign out_data[entry*DATA_WIDTH +: DATA_WIDTH] = payload[entry];
assign out_route[entry*16 +: 16] = route_header[entry];
assign pending_words[entry] = {1'b0, queue_level[entry]}
    + prefetch_valid[entry] + (vc_state[entry] != VC_IDLE);
assign pending_count[entry*(QUEUE_PTR_BITS+1) +: (QUEUE_PTR_BITS+1)]
    = pending_words[entry];

always @(posedge clk) begin
    if (i_ce) begin
        if (queue_push[entry]) begin
            queue_route[entry][queue_wr[entry][QUEUE_INDEX_BITS-1:0]] <=
                in_route[entry*16 +: 16];
            queue_port[entry][queue_wr[entry][QUEUE_INDEX_BITS-1:0]] <=
                in_route[entry*16 +: 16] % PORT_MODULUS;
            queue_data[entry][queue_wr[entry][QUEUE_INDEX_BITS-1:0]] <=
                in_data[entry*DATA_WIDTH +: DATA_WIDTH];
            queue_wr[entry] <= queue_wr[entry] + 1'b1;
        end
        if (queue_pop[entry]) begin
            prefetch_route[entry] <=
                queue_route[entry][queue_rd[entry][QUEUE_INDEX_BITS-1:0]];
            prefetch_port[entry] <=
                queue_port[entry][queue_rd[entry][QUEUE_INDEX_BITS-1:0]];
            prefetch_data[entry] <=
                queue_data[entry][queue_rd[entry][QUEUE_INDEX_BITS-1:0]];
            prefetch_valid[entry] <= 1'b1;
            queue_rd[entry] <= queue_rd[entry] + 1'b1;
        end else if (launch[entry])
            prefetch_valid[entry] <= 1'b0;
    end
end

            always @(posedge clk) begin
                if (i_ce) begin
                    case (vc_state[entry])
                        VC_IDLE: begin
if (launch[entry]) begin
    route_header[entry] <= prefetch_route[entry];
    payload[entry] <= prefetch_data[entry];
    target_port[entry] <= prefetch_port[entry];
    computed_port[entry] <= 16'd0;
    deadline[entry] <= prefetch_port[entry] + 16'd2;
                                vc_state[entry] <= VC_ROUTING;
                            end
                        end

                        VC_ROUTING: begin
                            deadline[entry] <= deadline[entry] - 16'd1;
// Advance the port selector one position per setup cycle.
if (computed_port[entry] == target_port[entry])
    vc_state[entry] <= VC_WAITING;
else
    computed_port[entry] <= computed_port[entry] + 16'd1;
                        end

                        VC_WAITING: begin
                            assigned_vc[entry] <= DEDICATED_VC;
                            deadline[entry] <= deadline[entry] - 16'd1;
                            vc_state[entry] <= VC_ACTIVE;
                        end

                        VC_ACTIVE: begin
                            // Retain the word until the output handshake.
                            if (out_ready[entry])
                                vc_state[entry] <= VC_IDLE;
                        end
                    endcase
                end
            end
        end
    endgenerate

    // One property: neither monitored routing operation may have
    // an expired deadline while the diagnostic window is open.
    always @(posedge clk) begin
        if (window) begin
            assert (
                ((vc_state[0] == VC_IDLE)
                 || (vc_state[0] == VC_ACTIVE)
                 || (deadline[0] != 16'd0))
                &&
                ((vc_state[1] == VC_IDLE)
                 || (vc_state[1] == VC_ACTIVE)
                 || (deadline[1] != 16'd0))
            );
        end
    end
endmodule
