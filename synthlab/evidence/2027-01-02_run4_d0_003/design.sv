module rotating_writeback_file #(
    parameter integer DATA_W = 128,
    parameter integer REG_COUNT = 8
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_valid,
    output wire o_ready,
    input  wire i_write,
    input  wire i_rotate,
    input  wire [$clog2(REG_COUNT)-1:0] i_index,
    input  wire [DATA_W-1:0] i_wdata,
    output wire o_valid,
    output wire [DATA_W-1:0] o_data
);
    // REG_COUNT is a power of two, at least two. Narrow additions wrap
    // around the rotating region.
    localparam integer INDEX_W = $clog2(REG_COUNT);
    localparam [INDEX_W-1:0] INDEX_ZERO = {INDEX_W{1'b0}};
    localparam [INDEX_W-1:0] INDEX_ONE =
        {{(INDEX_W-1){1'b0}}, 1'b1};
    localparam [1:0] PH_IDLE = 2'd0;
    localparam [1:0] PH_MAP  = 2'd1;
    localparam [1:0] PH_READ = 2'd2;
    localparam [1:0] PH_RESP = 2'd3;

    reg [DATA_W-1:0] regfile [0:REG_COUNT-1];
    reg [INDEX_W-1:0] rotate_base;
    reg [INDEX_W-1:0] request_logical;
    reg [INDEX_W-1:0] read_slot;
    reg [INDEX_W-1:0] watch_logical;
    reg [INDEX_W-1:0] watch_phys;
    reg [DATA_W-1:0] write_shadow;
    reg [DATA_W-1:0] response_data;
    reg [1:0] phase;
    reg armed;

    wire [INDEX_W-1:0] input_map;
    wire [INDEX_W-1:0] request_map;
    wire [INDEX_W-1:0] watch_map;
    wire [INDEX_W-1:0] rotation_delta;
    wire take_request;

    assign input_map = rotate_base + i_index;
    assign request_map = rotate_base + request_logical;
    assign watch_map = rotate_base + watch_logical;
    assign rotation_delta = i_rotate ? INDEX_ONE : INDEX_ZERO;

    assign o_ready = i_ce && (phase == PH_IDLE);
    assign take_request = i_valid && o_ready;

    // The response port is unbackpressured: each o_valid cycle delivers
    // one response. Disabling the unit postpones that delivery.
    assign o_valid = i_ce && (phase == PH_RESP);
    assign o_data = response_data;

    initial begin
        rotate_base = INDEX_ZERO;
        request_logical = INDEX_ZERO;
        read_slot = INDEX_ZERO;
        watch_logical = INDEX_ZERO;
        watch_phys = INDEX_ZERO;
        write_shadow = {DATA_W{1'b0}};
        response_data = {DATA_W{1'b0}};
        phase = PH_IDLE;
        armed = 1'b0;
        for (integer j = 0; j < REG_COUNT; j = j + 1)
            regfile[j] = {DATA_W{1'b0}};
    end

    // A request reads its logical register, optionally writing it first.
    // i_rotate marks an iteration advance. Outstanding logical names are
    // adjusted so they continue to identify the same physical registers.
    // Every accepted request produces exactly one response without needing
    // another request. i_ce low freezes all stored state.
    always @(posedge clk) begin
        if (i_ce) begin
            case (phase)
                PH_IDLE: begin
                    if (take_request) begin
                        rotate_base <= rotate_base + rotation_delta;
                        request_logical <= i_index - rotation_delta;
                        if (i_write) begin
                            regfile[input_map] <= i_wdata;
                            watch_phys <= input_map;
                            watch_logical <= i_index - rotation_delta;
                            write_shadow <= i_wdata;
                            // Q: the first accepted writeback.
                            armed <= 1'b1;
                        end else begin
                            watch_logical <= watch_logical - rotation_delta;
                        end
                        phase <= PH_MAP;
                    end
                end
                PH_MAP: begin
                    read_slot <= request_map;
                    phase <= PH_READ;
                end
                PH_READ: begin
                    response_data <= regfile[read_slot];
                    phase <= PH_RESP;
                end
                PH_RESP: begin
                    phase <= PH_IDLE;
                end
            endcase
        end
    end

    // After Q, observing the most recently written physical register must
    // reproduce the value recorded at that earlier accepted writeback.
    always @(*) begin
        if (armed && (phase == PH_RESP) &&
            (request_logical == watch_logical))
            assert (response_data == write_shadow);
    end
endmodule
