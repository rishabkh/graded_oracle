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
    output wire [1:0]            burst_worst_resp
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

    assign s_arready = !active && (q_count == CNT_W'(0))
                       && ({1'b0, s_arlen} < MAX_BEATS9);
    assign m_arvalid = active && (beats_remaining != CNT_W'(0))
                       && !ar_sent && (q_count < CAPACITY);
    assign m_araddr = running_addr;
    assign m_rready = active && ar_sent && (q_count < CAPACITY);

    assign s_rvalid = |head_select;
    assign s_rid = saved_id;
    assign s_rdata = data_mem[rptr];
    assign s_rresp = resp_mem[rptr];
    assign s_rlast = (beat_index[rptr] == burst_beats - CNT_W'(1));
    assign burst_worst_resp = worst_resp;

    wire arm_fire = s_arvalid && s_arready;
    wire lite_ar_fire = m_arvalid && m_arready;
    wire lite_r_fire = m_rvalid && m_rready;
    wire retire_fire = s_rvalid && s_rready;
    wire start_fire = lite_ar_fire && (returned_beats == CNT_W'(0));
    wire finish_fire = retire_fire && s_rlast;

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

    // Every state change is caused by an interface handshake. Holding
    // all incoming valids and readies low freezes all state and storage.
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
            data_mem[wptr] <= m_rdata;
            resp_mem[wptr] <= m_rresp;
            beat_index[wptr] <= returned_beats;
            entry_valid[wptr] <= 1'b1;
            wptr <= (wptr == LAST_PTR) ? PTR_W'(0) : wptr + PTR_W'(1);
            ar_sent <= 1'b0;
            returned_beats <= returned_beats + CNT_W'(1);
            beats_remaining <= beats_remaining - CNT_W'(1);
            running_addr <= running_addr + BEAT_BYTES;
            if (m_rresp > worst_resp)
                worst_resp <= m_rresp;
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

        case ({lite_r_fire, retire_fire})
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

    // After the first accepted burst, an observed finish must have been
    // recognized by the arm-then-start-then-finish chain machine.
    always @(posedge clk)
        if (scope_armed && $stable(ordered_finish))
            assert ($stable(finish_toggle));
endmodule
