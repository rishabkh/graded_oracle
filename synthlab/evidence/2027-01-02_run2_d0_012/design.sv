module vector_frame_register_file #(
    parameter integer NREGS = 32'd12,
    parameter integer LANES = 32'd4,
    parameter integer DATA_W = 32'd32
) (
    input  wire                         clk,
    input  wire                         i_ce,
    input  wire                         q,
    input  wire [LANES*32-1:0]          lane_raddr,
    input  wire [LANES*32-1:0]          lane_waddr,
    input  wire [LANES*DATA_W-1:0]      lane_addend,
    input  wire                         cfg_we,
    input  wire [31:0]                  cfg_addr,
    input  wire [31:0]                  cfg_data,
    output reg  [LANES*DATA_W-1:0]      lane_result,
    output reg  [LANES*DATA_W-1:0]      frame_data,
    output wire                         frame_valid,
    output wire [31:0]                  frame_ticket,
    output reg  [31:0]                  reserve_seq,
    output reg  [31:0]                  arm_seq,
    output reg  [31:0]                  start_seq,
    output reg  [31:0]                  finish_seq
);
    localparam [2:0] PH_READ   = 3'd0;
    localparam [2:0] PH_ARM    = 3'd1;
    localparam [2:0] PH_START  = 3'd2;
    localparam [2:0] PH_FINISH = 3'd3;
    localparam [2:0] PH_REPORT = 3'd4;
    localparam [31:0] REG_COUNT = NREGS;
    localparam [31:0] WORD_BITS = DATA_W;
    localparam [31:0] ELEN_MOD = DATA_W - 32'd2;
    localparam [DATA_W-1:0] WORD_ONE = {{(DATA_W-1){1'b0}}, 1'b1};

    // Each enabled edge executes every lane's read/add/write operation.
    // lane_result returns every operation's result at that edge: no queue,
    // request handshake, or receiver action is needed. Addresses wrap.
    // Configuration writes are independent, always accepted when enabled,
    // and simultaneous reads observe the old configuration and word values.
    reg [DATA_W-1:0] vrf [0:LANES-1][0:NREGS-1];
    reg [31:0] elem_cfg [0:NREGS-1];

    // A separate autonomous monitor samples one vector every five enabled
    // clocks and emits packed start/payload/stop frames. It does not throttle
    // the ALU ports. Its transaction stages are reserve, arm, start, finish.
    reg [DATA_W-1:0] reserved_word [0:LANES-1];
    reg [31:0] reserved_elen [0:LANES-1];
    reg [DATA_W-1:0] armed_word [0:LANES-1];
    reg [DATA_W-1:0] started_word [0:LANES-1];
    reg [2:0] phase;
    reg arm_seen;
    reg start_seen;
    reg scope_armed;
    reg pv;

    wire [31:0] cfg_index = cfg_addr % REG_COUNT;
    assign frame_valid = i_ce && (phase == PH_REPORT);
    assign frame_ticket = finish_seq;

    integer init_lane;
    integer init_reg;
    initial begin
        phase = PH_READ;
        reserve_seq = 32'd0;
        arm_seq = 32'd0;
        start_seq = 32'd0;
        finish_seq = 32'd0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        scope_armed = 1'b0;
        pv = 1'b0;
        lane_result = {(LANES*DATA_W){1'b0}};
        frame_data = {(LANES*DATA_W){1'b0}};
        for (init_reg = 32'd0; init_reg < NREGS; init_reg = init_reg + 32'd1)
            elem_cfg[init_reg] = 32'd7;
        for (init_lane = 32'd0; init_lane < LANES; init_lane = init_lane + 32'd1) begin
            reserved_word[init_lane] = {DATA_W{1'b0}};
            reserved_elen[init_lane] = 32'd0;
            armed_word[init_lane] = {DATA_W{1'b0}};
            started_word[init_lane] = {DATA_W{1'b0}};
            for (init_reg = 32'd0; init_reg < NREGS; init_reg = init_reg + 32'd1)
                vrf[init_lane][init_reg] = {DATA_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (i_ce && cfg_we)
            elem_cfg[cfg_index] <= cfg_data;
    end

    genvar lane;
    generate
        for (lane = 32'd0; lane < LANES; lane = lane + 32'd1) begin : g_lane
            wire [31:0] read_index;
            wire [31:0] write_index;
            wire [31:0] effective_elen;
            wire [DATA_W-1:0] read_word;
            wire [DATA_W-1:0] alu_word;
            wire [DATA_W-1:0] payload_mask;

            assign read_index = lane_raddr[lane*32 +: 32] % REG_COUNT;
            assign write_index = lane_waddr[lane*32 +: 32] % REG_COUNT;
            assign read_word = vrf[lane][read_index];
            assign alu_word = read_word + lane_addend[lane*DATA_W +: DATA_W];
            // Raw configuration is unrestricted; its effective element
            // length leaves room for a start bit and a stop bit.
            assign effective_elen = 32'd1 + (elem_cfg[read_index] % ELEN_MOD);
            assign payload_mask = {DATA_W{1'b1}} >> (WORD_BITS - reserved_elen[lane]);

            always @(posedge clk) begin
                if (i_ce) begin
                    vrf[lane][write_index] <= alu_word;
                    lane_result[lane*DATA_W +: DATA_W] <= alu_word;
                    case (phase)
                        PH_READ: begin
                            reserved_word[lane] <= alu_word;
                            reserved_elen[lane] <= effective_elen;
                        end
                        PH_ARM: begin
                            armed_word[lane] <=
                                ((reserved_word[lane] & payload_mask) << 32'd1) |
                                (WORD_ONE << (reserved_elen[lane] + 32'd1));
                        end
                        PH_START: begin
                            started_word[lane] <= armed_word[lane];
                        end
                        PH_FINISH: begin
                            frame_data[lane*DATA_W +: DATA_W] <= started_word[lane];
                        end
                        default: begin end
                    endcase
                end
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (i_ce) begin
            // Holding i_ce low freezes even the checker bookkeeping.
            pv <= 1'b1;
            if (q)
                scope_armed <= 1'b1;
            case (phase)
                PH_READ: begin
                    reserve_seq <= reserve_seq + 32'd1;
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    phase <= PH_ARM;
                end
                PH_ARM: begin
                    arm_seq <= arm_seq + 32'd1;
                    arm_seen <= 1'b1;
                    phase <= PH_START;
                end
                PH_START: begin
                    start_seq <= start_seq + 32'd1;
                    start_seen <= 1'b1;
                    phase <= PH_FINISH;
                end
                PH_FINISH: begin
                    finish_seq <= finish_seq + 32'd1;
                    phase <= PH_REPORT;
                end
                PH_REPORT: begin
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    phase <= PH_READ;
                end
                default: begin
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    phase <= PH_READ;
                end
            endcase
        end
    end

    // After Q, every reported finish must have both earlier stages behind
    // it, and must identify the same reserved, armed, and started snapshot.
    always @(posedge clk) begin
        if (pv && scope_armed && (phase == PH_REPORT))
            assert ($past(arm_seen) && $past(start_seen) &&
                    (finish_seq == $past(reserve_seq)) &&
                    (finish_seq == $past(arm_seq)) &&
                    (finish_seq == $past(start_seq)));
    end
endmodule