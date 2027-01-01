module axi_read_burst_downconverter #(
    parameter integer DATA_W = 128,
    parameter integer DEPTH = 24,
    parameter integer ADDR_W = 32,
    parameter integer ID_W = 4
) (
    input  wire                  clk,
    input  wire                  s_arvalid,
    output wire                  s_arready,
    input  wire [ID_W-1:0]       s_arid,
    input  wire [ADDR_W-1:0]     s_araddr,
    input  wire [7:0]            s_arlen,
    output wire                  s_rvalid,
    input  wire                  s_rready,
    output wire [ID_W-1:0]       s_rid,
    output wire [DATA_W-1:0]     s_rdata,
    output wire [1:0]            s_rresp,
    output wire                  s_rlast,
    output wire                  m_arvalid,
    input  wire                  m_arready,
    output wire [ADDR_W-1:0]     m_araddr,
    input  wire                  m_rvalid,
    output wire                  m_rready,
    input  wire [DATA_W-1:0]     m_rdata,
    input  wire [1:0]            m_rresp,
output wire [1:0]            burst_worst_resp,
output wire                  response_commit_valid,
output wire [ADDR_W-1:0]     response_commit_addr,
output wire [1:0]            response_commit_worst,
output wire                  response_buffer_busy
);
    // Read-only, fixed-word-size INCR specialization. Each Lite request
    // is one beat. Supported burst lengths are 1 through DEPTH.
    // DEPTH is in 1..256; DATA_W/8 is a power of two.
    localparam integer PTR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam integer CNT_W = $clog2(DEPTH + 1);
    localparam integer SUM_W = CNT_W + 1;
    localparam integer BYTE_LG = $clog2(DATA_W / 8);
    localparam [CNT_W-1:0] CAPACITY = CNT_W'(DEPTH);
    localparam [SUM_W-1:0] CAPACITY_EXT = SUM_W'(DEPTH);
    localparam [8:0] MAX_BEATS9 = 9'(DEPTH);
    localparam [PTR_W-1:0] LAST_PTR = PTR_W'(DEPTH - 1);
    localparam [ADDR_W-1:0] BEAT_BYTES = ADDR_W'(DATA_W / 8);
    localparam [1:0] IDLE = 2'd0, ARMED = 2'd1, STARTED = 2'd2;
localparam integer RX_DEPTH = 4;
localparam integer RX_AW = $clog2(RX_DEPTH);
localparam integer RX_PW = RX_AW + 1;
localparam [RX_PW-1:0] RX_CAPACITY = RX_PW'(RX_DEPTH);

    reg active, ar_sent;
    reg [ID_W-1:0] saved_id;
    reg [ADDR_W-1:0] base_addr, running_addr;
    reg [CNT_W-1:0] burst_beats, beats_remaining;
    reg [CNT_W-1:0] returned_beats, delivered_beats, q_count;
    reg [PTR_W-1:0] rptr, wptr;
    reg [1:0] worst_resp;

    reg [DATA_W-1:0] data_mem [0:DEPTH-1];
    reg [1:0] resp_mem [0:DEPTH-1];
    reg [CNT_W-1:0] beat_index [0:DEPTH-1];
    reg [DEPTH-1:0] entry_valid;

    // Arm/start/finish chain recognizer. The scope latch is also a
    // past-valid guard: it cannot be high at the first sampled edge.
    reg scope_armed;
    reg [1:0] order_phase;
    reg ordered_finish, finish_toggle;
// Return records cross a bank-read stage before the ring write stage.
reg [CNT_W-1:0] received_beats;
reg [RX_PW-1:0] rx_rptr, rx_wptr;
reg [DATA_W-1:0] rx_data_mem [0:RX_DEPTH-1];
reg [1:0] rx_resp_mem [0:RX_DEPTH-1];
reg [1:0] rx_worst_mem [0:RX_DEPTH-1];
reg [CNT_W-1:0] rx_index_mem [0:RX_DEPTH-1];
reg [ADDR_W-1:0] rx_addr_mem [0:RX_DEPTH-1];
reg prefetch_valid;
reg [DATA_W-1:0] prefetch_data;
reg [1:0] prefetch_resp, prefetch_worst;
reg [CNT_W-1:0] prefetch_index;
reg [ADDR_W-1:0] prefetch_addr;
reg stage_valid;
reg [DATA_W-1:0] stage_data;
reg [1:0] stage_resp, stage_worst;
reg [CNT_W-1:0] stage_index;
reg [ADDR_W-1:0] stage_addr;
wire rx_empty, rx_full;
wire [RX_PW-1:0] rx_used;
wire [RX_DEPTH-1:0] rx_head_select;
wire [RX_AW-1:0] rx_distance [0:RX_DEPTH-1];
wire rx_push, rx_pop, promote_fire, commit_fire;
wire [1:0] next_worst_resp;
reg [DATA_W-1:0] rx_head_data;
reg [1:0] rx_head_resp, rx_head_worst;
reg [CNT_W-1:0] rx_head_index;
reg [ADDR_W-1:0] rx_head_addr;
integer rx_scan;
integer rx_init;

    wire [DEPTH-1:0] head_select;
    wire [CNT_W-1:0] slot_distance [0:DEPTH-1];
    wire [SUM_W-1:0] tail_sum;
    wire [PTR_W-1:0] expected_wptr;
    assign tail_sum = SUM_W'(rptr) + SUM_W'(q_count);
    assign expected_wptr = PTR_W'((tail_sum >= CAPACITY_EXT)
                                ? tail_sum - CAPACITY_EXT : tail_sum);

    genvar g;
    generate for (g = 0; g < DEPTH; g = g + 1) begin : slots
        localparam [PTR_W-1:0] SLOT_PTR = PTR_W'(g);
        localparam [CNT_W-1:0] SLOT_COUNT = CNT_W'(g);
        assign slot_distance[g] = (SLOT_COUNT >= CNT_W'(rptr))
            ? SLOT_COUNT - CNT_W'(rptr)
            : CAPACITY - CNT_W'(rptr) + SLOT_COUNT;
        // Only the oldest occupied slot can be presented for retirement.
        assign head_select[g] = entry_valid[g] && (rptr == SLOT_PTR);
    end endgenerate
genvar rg;
generate for (rg = 0; rg < RX_DEPTH; rg = rg + 1) begin : return_slots
    localparam [RX_AW-1:0] RX_SLOT = RX_AW'(rg);
    assign rx_distance[rg] = RX_SLOT - rx_rptr[RX_AW-1:0];
    assign rx_head_select[rg] = !rx_empty
        && (rx_rptr[RX_AW-1:0] == RX_SLOT);
end endgenerate
always @(*) begin
    rx_head_data = {DATA_W{1'b0}};
    rx_head_resp = 2'd0;
    rx_head_worst = 2'd0;
    rx_head_index = CNT_W'(0);
    rx_head_addr = {ADDR_W{1'b0}};
    for (rx_scan = 0; rx_scan < RX_DEPTH; rx_scan = rx_scan + 1) begin
        if (rx_head_select[rx_scan]) begin
            rx_head_data = rx_data_mem[rx_scan];
            rx_head_resp = rx_resp_mem[rx_scan];
            rx_head_worst = rx_worst_mem[rx_scan];
            rx_head_index = rx_index_mem[rx_scan];
            rx_head_addr = rx_addr_mem[rx_scan];
        end
    end
end
assign rx_empty = (rx_wptr == rx_rptr);
assign rx_full = (rx_wptr[RX_AW-1:0] == rx_rptr[RX_AW-1:0])
                 && (rx_wptr[RX_AW] != rx_rptr[RX_AW]);
assign rx_used = rx_wptr - rx_rptr;

    assign s_arready = !active && (q_count == CNT_W'(0))
&& rx_empty && !prefetch_valid && !stage_valid
&& ({1'b0, s_arlen} < MAX_BEATS9);
    assign m_arvalid = active && (beats_remaining != CNT_W'(0))
&& !ar_sent && !rx_full;
    assign m_araddr = running_addr;
assign m_rready = active && ar_sent && !rx_full;

    assign s_rvalid = |head_select;
    assign s_rid = saved_id;
    assign s_rdata = data_mem[rptr];
    assign s_rresp = resp_mem[rptr];
    assign s_rlast = (beat_index[rptr] == burst_beats - CNT_W'(1));
    assign burst_worst_resp = worst_resp;
assign response_commit_valid = commit_fire;
assign response_commit_addr = stage_addr;
assign response_commit_worst = stage_worst;
assign response_buffer_busy = !rx_empty || prefetch_valid || stage_valid;

    wire arm_fire = s_arvalid && s_arready;
    wire lite_ar_fire = m_arvalid && m_arready;
    wire lite_r_fire = m_rvalid && m_rready;
    wire retire_fire = s_rvalid && s_rready;
wire start_fire = lite_ar_fire && (received_beats == CNT_W'(0));
    wire finish_fire = retire_fire && s_rlast;
assign next_worst_resp = (m_rresp > worst_resp)
                         ? m_rresp : worst_resp;
assign rx_push = lite_r_fire;
assign commit_fire = active && stage_valid
                     && (q_count < CAPACITY);
assign promote_fire = prefetch_valid
                      && (!stage_valid || commit_fire);
assign rx_pop = !rx_empty
                && (!prefetch_valid || promote_fire);

    integer i;
    initial begin
        active = 1'b0;
        ar_sent = 1'b0;
        saved_id = {ID_W{1'b0}};
        base_addr = {ADDR_W{1'b0}};
        running_addr = {ADDR_W{1'b0}};
        burst_beats = CNT_W'(0);
        beats_remaining = CNT_W'(0);
        returned_beats = CNT_W'(0);
        delivered_beats = CNT_W'(0);
        q_count = CNT_W'(0);
        rptr = PTR_W'(0);
        wptr = PTR_W'(0);
        worst_resp = 2'd0;
        entry_valid = {DEPTH{1'b0}};
        scope_armed = 1'b0;
        order_phase = IDLE;
        ordered_finish = 1'b0;
        finish_toggle = 1'b0;
        for (i = 0; i < DEPTH; i = i + 1) begin
            data_mem[i] = {DATA_W{1'b0}};
            resp_mem[i] = 2'd0;
            beat_index[i] = CNT_W'(0);
        end
    end
initial begin
    received_beats = CNT_W'(0);
    rx_rptr = RX_PW'(0);
    rx_wptr = RX_PW'(0);
    prefetch_valid = 1'b0;
    prefetch_data = {DATA_W{1'b0}};
    prefetch_resp = 2'd0;
    prefetch_worst = 2'd0;
    prefetch_index = CNT_W'(0);
    prefetch_addr = {ADDR_W{1'b0}};
    stage_valid = 1'b0;
    stage_data = {DATA_W{1'b0}};
    stage_resp = 2'd0;
    stage_worst = 2'd0;
    stage_index = CNT_W'(0);
    stage_addr = {ADDR_W{1'b0}};
    for (rx_init = 0; rx_init < RX_DEPTH; rx_init = rx_init + 1) begin
        rx_data_mem[rx_init] = {DATA_W{1'b0}};
        rx_resp_mem[rx_init] = 2'd0;
        rx_worst_mem[rx_init] = 2'd0;
        rx_index_mem[rx_init] = CNT_W'(0);
        rx_addr_mem[rx_init] = {ADDR_W{1'b0}};
    end
end
always @(posedge clk) begin
    if (arm_fire)
        received_beats <= CNT_W'(0);
    if (lite_r_fire)
        received_beats <= received_beats + CNT_W'(1);
    if (rx_push) begin
        rx_data_mem[rx_wptr[RX_AW-1:0]] <= m_rdata;
        rx_resp_mem[rx_wptr[RX_AW-1:0]] <= m_rresp;
        rx_worst_mem[rx_wptr[RX_AW-1:0]] <= next_worst_resp;
        rx_index_mem[rx_wptr[RX_AW-1:0]] <= received_beats;
        rx_addr_mem[rx_wptr[RX_AW-1:0]] <= running_addr;
        rx_wptr <= rx_wptr + RX_PW'(1);
    end
    if (rx_pop) begin
        prefetch_data <= rx_head_data;
        prefetch_resp <= rx_head_resp;
        prefetch_worst <= rx_head_worst;
        prefetch_index <= rx_head_index;
        prefetch_addr <= rx_head_addr;
        rx_rptr <= rx_rptr + RX_PW'(1);
    end
    if (promote_fire) begin
        stage_data <= prefetch_data;
        stage_resp <= prefetch_resp;
        stage_worst <= prefetch_worst;
        stage_index <= prefetch_index;
        stage_addr <= prefetch_addr;
    end
    case ({rx_pop, promote_fire})
        2'b10, 2'b11: prefetch_valid <= 1'b1;
        2'b01: prefetch_valid <= 1'b0;
        default: begin end
    endcase
    case ({promote_fire, commit_fire})
        2'b10, 2'b11: stage_valid <= 1'b1;
        2'b01: stage_valid <= 1'b0;
        default: begin end
    endcase
end

// Lite handshakes advance receipt progress; buffered records can
// continue to the return ring independently of the Lite bus.
    always @(posedge clk) begin
        if (arm_fire) begin
            active <= 1'b1;
            ar_sent <= 1'b0;
            saved_id <= s_arid;
            base_addr <= s_araddr;
            running_addr <= s_araddr;
            burst_beats <= CNT_W'({1'b0, s_arlen} + 9'd1);
            beats_remaining <= CNT_W'({1'b0, s_arlen} + 9'd1);
            returned_beats <= CNT_W'(0);
            delivered_beats <= CNT_W'(0);
            worst_resp <= 2'd0;
            scope_armed <= 1'b1;
        end

        if (lite_ar_fire)
            ar_sent <= 1'b1;

        if (lite_r_fire) begin
            ar_sent <= 1'b0;
            beats_remaining <= beats_remaining - CNT_W'(1);
            running_addr <= running_addr + BEAT_BYTES;
            if (m_rresp > worst_resp)
                worst_resp <= m_rresp;
        end
if (commit_fire) begin
    data_mem[wptr] <= stage_data;
    resp_mem[wptr] <= stage_resp;
    beat_index[wptr] <= stage_index;
    entry_valid[wptr] <= 1'b1;
    wptr <= (wptr == LAST_PTR) ? PTR_W'(0) : wptr + PTR_W'(1);
    returned_beats <= returned_beats + CNT_W'(1);
end

        if (retire_fire) begin
            entry_valid[rptr] <= 1'b0;
            rptr <= (rptr == LAST_PTR) ? PTR_W'(0) : rptr + PTR_W'(1);
            delivered_beats <= delivered_beats + CNT_W'(1);
            if (finish_fire) begin
                active <= 1'b0;
                finish_toggle <= !finish_toggle;
            end
        end

case ({commit_fire, retire_fire})
            2'b10: q_count <= q_count + CNT_W'(1);
            2'b01: q_count <= q_count - CNT_W'(1);
            default: begin end
        endcase

        case (order_phase)
            IDLE: if (arm_fire) order_phase <= ARMED;
            ARMED: if (start_fire) order_phase <= STARTED;
            STARTED: if (finish_fire) begin
                order_phase <= IDLE;
                ordered_finish <= !ordered_finish;
            end
            default: begin end
        endcase
    end
always @(posedge clk)
    if (response_commit_valid)
        assert ((stage_index == returned_beats)
                && (stage_addr == (base_addr
                    + (ADDR_W'(returned_beats) << BYTE_LG)))
                && (stage_resp <= stage_worst)
                && (stage_worst <= worst_resp));

    // After the first accepted burst, an observed finish must have been
    // recognized by the arm-then-start-then-finish chain machine.
    always @(posedge clk)
        if (scope_armed && $stable(ordered_finish))
            assert ($stable(finish_toggle));
endmodule
