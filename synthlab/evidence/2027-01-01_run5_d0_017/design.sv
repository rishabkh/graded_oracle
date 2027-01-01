module stereo_uop_decoder #(
    parameter integer WORD_BITS = 16,
    parameter integer COUNT_BITS = 16,
    parameter integer LANES = 4
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  i_ready,
    input  wire [WORD_BITS-1:0]   i_instruction,
    output wire                  o_valid,
    input  wire                  i_out_ready,
    output reg  [WORD_BITS-1:0]   o_immediate,
    output reg  [COUNT_BITS-1:0]  o_left_lanes,
    output reg  [COUNT_BITS-1:0]  o_right_lanes,
    output reg  [COUNT_BITS-1:0]  o_match_lanes,
    output wire                  o_rectify_left,
    output wire                  o_rectify_right,
    output wire                  o_match_enable,
    output wire [COUNT_BITS-1:0]  o_reserved_lanes
);
    // Legal parameters: LANES >= 1, enough immediate bits for three
    // lane fields, and enough COUNT_BITS to represent 3*LANES.
    localparam integer LANE_BITS = (LANES <= 1) ? 1 : $clog2(LANES);
    localparam [COUNT_BITS-1:0] COUNT_ZERO = {COUNT_BITS{1'b0}};
    localparam [COUNT_BITS-1:0] COUNT_ONE =
        {{(COUNT_BITS-1){1'b0}}, 1'b1};
    localparam [COUNT_BITS-1:0] LANE_COUNT = LANES;
    localparam [COUNT_BITS-1:0] MAX_RESERVED =
        LANE_COUNT + LANE_COUNT + LANE_COUNT;

    typedef enum logic [0:0] {
        IDLE = 1'b0,
        EMIT = 1'b1
    } state_t;
    state_t state;

    // Independent modular reservation ledgers for the three engines.
    reg [COUNT_BITS-1:0] left_issued;
    reg [COUNT_BITS-1:0] left_retired;
    reg [COUNT_BITS-1:0] right_issued;
    reg [COUNT_BITS-1:0] right_retired;
    reg [COUNT_BITS-1:0] match_issued;
    reg [COUNT_BITS-1:0] match_retired;

    wire [COUNT_BITS-1:0] left_live;
    wire [COUNT_BITS-1:0] right_live;
    wire [COUNT_BITS-1:0] match_live;

    assign left_live = left_issued - left_retired;
    assign right_live = right_issued - right_retired;
    assign match_live = match_issued - match_retired;
    assign o_reserved_lanes = left_live + right_live + match_live;

    assign i_ready = (state == IDLE);
    assign o_valid = (state == EMIT);
    assign o_rectify_left = (o_left_lanes != COUNT_ZERO);
    assign o_rectify_right = (o_right_lanes != COUNT_ZERO);
    assign o_match_enable = (o_match_lanes != COUNT_ZERO);

    // Opcode bits 0, 1 and 2 enable left rectification, right
    // rectification and matching. Bit 3 selects signed immediates.
    wire [3:0] opcode;
    wire [COUNT_BITS-1:0] left_code;
    wire [COUNT_BITS-1:0] right_code;
    wire [COUNT_BITS-1:0] match_code;
    wire [COUNT_BITS-1:0] need_left;
    wire [COUNT_BITS-1:0] need_right;
    wire [COUNT_BITS-1:0] need_match;
    wire [WORD_BITS-1:0] decoded_immediate;

    assign opcode = i_instruction[WORD_BITS-1 -: 4];
    assign left_code = {
        {(COUNT_BITS-LANE_BITS){1'b0}},
        i_instruction[LANE_BITS-1:0]
    };
    assign right_code = {
        {(COUNT_BITS-LANE_BITS){1'b0}},
        i_instruction[(2*LANE_BITS)-1:LANE_BITS]
    };
    assign match_code = {
        {(COUNT_BITS-LANE_BITS){1'b0}},
        i_instruction[(3*LANE_BITS)-1:2*LANE_BITS]
    };

    // An enabled engine receives code+1 lanes, capped at LANES.
    assign need_left = opcode[0] ?
        ((left_code < LANE_COUNT) ? left_code + COUNT_ONE : LANE_COUNT)
        : COUNT_ZERO;
    assign need_right = opcode[1] ?
        ((right_code < LANE_COUNT) ? right_code + COUNT_ONE : LANE_COUNT)
        : COUNT_ZERO;
    assign need_match = opcode[2] ?
        ((match_code < LANE_COUNT) ? match_code + COUNT_ONE : LANE_COUNT)
        : COUNT_ZERO;
    assign decoded_immediate = {
        {4{opcode[3] && i_instruction[WORD_BITS-5]}},
        i_instruction[WORD_BITS-5:0]
    };

    initial begin
        state = IDLE;
        left_issued = COUNT_ZERO;
        left_retired = COUNT_ZERO;
        right_issued = COUNT_ZERO;
        right_retired = COUNT_ZERO;
        match_issued = COUNT_ZERO;
        match_retired = COUNT_ZERO;
        o_immediate = {WORD_BITS{1'b0}};
        o_left_lanes = COUNT_ZERO;
        o_right_lanes = COUNT_ZERO;
        o_match_lanes = COUNT_ZERO;
    end

    // One registered micro-operation. Acceptance immediately publishes
    // it for the following cycle, independently of downstream ready.
    // With i_valid=0 and i_out_ready=0 every register holds its value.
    always @(posedge clk) begin
        case (state)
            IDLE: begin
                if (i_valid && i_ready) begin
                    o_immediate <= decoded_immediate;
                    o_left_lanes <= need_left;
                    o_right_lanes <= need_right;
                    o_match_lanes <= need_match;
                    left_issued <= left_issued + need_left;
                    right_issued <= right_issued + need_right;
                    match_issued <= match_issued + need_match;
                    state <= EMIT;
                end
            end
            EMIT: begin
                if (o_valid && i_out_ready) begin
                    left_retired <= left_retired + o_left_lanes;
                    right_retired <= right_retired + o_right_lanes;
                    match_retired <= match_retired + o_match_lanes;
                    state <= IDLE;
                end
            end
        endcase
    end

    // Globally, publication may reserve at most three engines' lanes.
    // o_valid is initially low, so cycle zero cannot have a rising edge.
    always @(posedge clk) begin
        if ($rose(o_valid))
            assert (o_reserved_lanes <= MAX_RESERVED);
    end
endmodule
