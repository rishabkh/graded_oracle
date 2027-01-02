module rotating_writeback_file #(
    parameter integer DATA_W = 128,
parameter integer REG_COUNT = 8,
parameter integer QUEUE_DEPTH = 4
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
output wire [DATA_W-1:0] o_data,
output wire [$clog2(QUEUE_DEPTH):0] o_pending_writes,
output wire o_writeback_valid,
output wire [$clog2(REG_COUNT)-1:0] o_writeback_index,
output wire [DATA_W-1:0] o_writeback_data
);
    // REG_COUNT is a power of two, at least two. Narrow additions wrap
    // around the rotating region.
    localparam integer INDEX_W = $clog2(REG_COUNT);
    localparam integer QUEUE_ADDR_W = $clog2(QUEUE_DEPTH);
    localparam integer WRITE_INTERVAL = 8;
    localparam integer TICK_W = $clog2(WRITE_INTERVAL);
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

    // QUEUE_DEPTH is a power of two, like REG_COUNT.
    reg [DATA_W-1:0] queue_data [0:QUEUE_DEPTH-1];
    reg [INDEX_W-1:0] queue_addr [0:QUEUE_DEPTH-1];
    reg [QUEUE_ADDR_W:0] queue_rptr, queue_wptr;
    reg [TICK_W-1:0] write_tick;
    reg writeback_valid;
    reg [INDEX_W-1:0] writeback_addr;
    reg [DATA_W-1:0] writeback_data;
    reg [DATA_W-1:0] forwarded_data;
    reg [QUEUE_ADDR_W-1:0] forward_slot;
    wire [QUEUE_ADDR_W:0] queue_used;
    wire [QUEUE_ADDR_W-1:0] queue_last;
    wire queue_empty, queue_full;
    wire queue_push, queue_pop;

    wire [INDEX_W-1:0] input_map;
    wire [INDEX_W-1:0] request_map;
    wire [INDEX_W-1:0] watch_map;
    wire [INDEX_W-1:0] rotation_delta;
    wire take_request;

    assign input_map = rotate_base + i_index;
    assign request_map = rotate_base + request_logical;
    assign watch_map = rotate_base + watch_logical;
    assign rotation_delta = i_rotate ? INDEX_ONE : INDEX_ZERO;

    assign queue_empty = (queue_wptr == queue_rptr);
    assign queue_full = (queue_wptr ==
        {~queue_rptr[QUEUE_ADDR_W], queue_rptr[QUEUE_ADDR_W-1:0]});
    assign queue_used = queue_wptr - queue_rptr;
    assign queue_last = queue_wptr[QUEUE_ADDR_W-1:0] - 1'b1;
    assign queue_push = take_request && i_write;
    assign queue_pop = i_ce && !queue_empty &&
        (write_tick == WRITE_INTERVAL-1);

    assign o_ready = i_ce && (phase == PH_IDLE) &&
        (!i_write || !queue_full);
    assign take_request = i_valid && o_ready;

    // The response port is unbackpressured: each o_valid cycle delivers
    // one response. Disabling the unit postpones that delivery.
    assign o_valid = i_ce && (phase == PH_RESP);
    assign o_data = response_data;
    assign o_pending_writes = queue_used + writeback_valid;
    assign o_writeback_valid = i_ce && writeback_valid;
    assign o_writeback_index = writeback_addr;
    assign o_writeback_data = writeback_data;

    // Search oldest to youngest so the latest matching store wins.
    always @(*) begin
        forwarded_data = regfile[read_slot];
        if (writeback_valid && (writeback_addr == read_slot))
            forwarded_data = writeback_data;
        forward_slot = {QUEUE_ADDR_W{1'b0}};
        for (integer f = 0; f < QUEUE_DEPTH; f = f + 1) begin
            forward_slot = queue_rptr[QUEUE_ADDR_W-1:0] + f;
            if ((f < queue_used) && (queue_addr[forward_slot] == read_slot))
                forwarded_data = queue_data[forward_slot];
        end
    end

    initial begin
        queue_rptr = {(QUEUE_ADDR_W+1){1'b0}};
        queue_wptr = {(QUEUE_ADDR_W+1){1'b0}};
        write_tick = {TICK_W{1'b0}};
        writeback_valid = 1'b0;
        writeback_addr = INDEX_ZERO;
        writeback_data = {DATA_W{1'b0}};
        for (integer q = 0; q < QUEUE_DEPTH; q = q + 1) begin
            queue_addr[q] = INDEX_ZERO;
            queue_data[q] = {DATA_W{1'b0}};
        end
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

    // A registered write port services one posted store per interval.
    always @(posedge clk) begin
        if (i_ce) begin
            if (write_tick == WRITE_INTERVAL-1)
                write_tick <= {TICK_W{1'b0}};
            else
                write_tick <= write_tick + 1'b1;
            writeback_valid <= queue_pop;
            if (queue_push) begin
                queue_data[queue_wptr[QUEUE_ADDR_W-1:0]] <= i_wdata;
                queue_addr[queue_wptr[QUEUE_ADDR_W-1:0]] <= input_map;
                queue_wptr <= queue_wptr + 1'b1;
            end
            if (queue_pop) begin
                writeback_data <= queue_data[queue_rptr[QUEUE_ADDR_W-1:0]];
                writeback_addr <= queue_addr[queue_rptr[QUEUE_ADDR_W-1:0]];
                queue_rptr <= queue_rptr + 1'b1;
            end
            if (writeback_valid)
                regfile[writeback_addr] <= writeback_data;
        end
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
                    response_data <= forwarded_data;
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

    always @(*) begin
        if (armed && (phase == PH_READ) &&
            (request_logical == watch_logical) &&
            (!queue_empty || writeback_valid))
            assert (forwarded_data == write_shadow);
    end
endmodule
