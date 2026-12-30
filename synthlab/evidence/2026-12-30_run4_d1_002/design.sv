module flash_clear_add_store #(
    parameter integer DEPTH = 32'd32,
    parameter integer DATA_W = 32'd32,
    parameter integer ADDR_W = (DEPTH <= 32'd1) ? 32'd1 : $clog2(DEPTH)
) (
    input  wire                    clk,
    input  wire                    i_ce,
    input  wire                    i_valid,
    output wire                    o_ready,
    input  wire [1:0]              i_cmd,
    input  wire [ADDR_W-32'd1:0]   i_addr,
    input  wire [DATA_W-32'd1:0]   i_a,
    input  wire [DATA_W-32'd1:0]   i_b,
    output reg                     o_done,
    output reg  [DATA_W-32'd1:0]   o_result,
    output wire                    o_trace_valid,
    output wire [ADDR_W-32'd1:0]    o_trace_addr,
    output wire [DATA_W-32'd1:0]    o_trace_data,
    output wire                    o_trace_error
);
    localparam [1:0] CMD_ADD        = 2'b00;
    localparam [1:0] CMD_CLEAR_OPEN = 2'b01;
    localparam [1:0] CMD_CLOSE      = 2'b10;
    localparam [1:0] CMD_READ       = 2'b11;

    reg [DATA_W-32'd1:0] data_ram [0:DEPTH-32'd1];
    reg [DEPTH-32'd1:0] valid_bits;
    reg [ADDR_W-32'd1:0] pending_addr;
    reg outstanding;
    reg window;
    reg [31:0] countdown;

    wire address_needed;
    wire address_legal;
    wire [DATA_W-32'd1:0] read_word;
    localparam integer TRACE_DEPTH = 32'd4;
    localparam integer TRACE_AW = $clog2(TRACE_DEPTH);
    localparam integer TRACE_PERIOD = 32'd4;
    localparam integer TRACE_TW = $clog2(TRACE_PERIOD);
    reg [DATA_W-32'd1:0] trace_data [0:TRACE_DEPTH-32'd1];
    reg [ADDR_W-32'd1:0] trace_addr [0:TRACE_DEPTH-32'd1];
    reg [TRACE_AW:0] trace_wptr;
    reg [TRACE_AW:0] trace_rptr;
    reg [TRACE_TW-32'd1:0] trace_phase;
    reg [TRACE_DEPTH-32'd1:0] trace_live;
    reg trace_conflict;
    wire trace_empty;
    wire trace_full;
    wire trace_push;
    wire trace_pop;
    wire [TRACE_AW:0] trace_used;
    integer trace_index;

    assign trace_empty = (trace_wptr == trace_rptr);
    assign trace_full = (trace_wptr[TRACE_AW] != trace_rptr[TRACE_AW]) &&
                        (trace_wptr[TRACE_AW-32'd1:0] ==
                         trace_rptr[TRACE_AW-32'd1:0]);
    assign trace_used = trace_wptr - trace_rptr;
    assign trace_push = i_valid && o_ready && (i_cmd == CMD_ADD);
    assign trace_pop = i_ce && (trace_phase == TRACE_PERIOD-32'd1) &&
                       !trace_empty;
    assign o_trace_valid = trace_pop;
    assign o_trace_addr = trace_addr[trace_rptr[TRACE_AW-32'd1:0]];
    assign o_trace_data = data_ram[o_trace_addr];
    assign o_trace_error = !valid_bits[o_trace_addr] ||
                          (trace_data[trace_rptr[TRACE_AW-32'd1:0]] != o_trace_data);

    always @(*) begin
        trace_live = {TRACE_DEPTH{1'b0}};
        trace_conflict = 1'b0;
        for (trace_index = 32'd0; trace_index < TRACE_DEPTH;
             trace_index = trace_index + 32'd1) begin
            if (trace_full)
                trace_live[trace_index] = 1'b1;
            else if (trace_wptr[TRACE_AW-32'd1:0] >= trace_rptr[TRACE_AW-32'd1:0])
                trace_live[trace_index] =
                    (trace_index >= trace_rptr[TRACE_AW-32'd1:0]) &&
                    (trace_index < trace_wptr[TRACE_AW-32'd1:0]);
            else
                trace_live[trace_index] =
                    (trace_index >= trace_rptr[TRACE_AW-32'd1:0]) ||
                    (trace_index < trace_wptr[TRACE_AW-32'd1:0]);
            if (trace_live[trace_index] && (trace_addr[trace_index] == i_addr))
                trace_conflict = 1'b1;
        end
    end


    assign address_needed = (i_cmd == CMD_ADD) || (i_cmd == CMD_READ);
    assign address_legal = (i_addr < DEPTH);
    assign o_ready = i_ce && !outstanding &&
                     (!address_needed || address_legal) &&
                     ((i_cmd != CMD_ADD) || (!trace_full && !trace_conflict)) &&
                     ((i_cmd != CMD_CLEAR_OPEN) || trace_empty);

    // Invalid entries read as zero, without clearing the data array.
    assign read_word = address_legal ?
                       (valid_bits[i_addr] ? data_ram[i_addr] :
                        {DATA_W{1'b0}}) : {DATA_W{1'b0}};

    integer init_index;
    initial begin
        valid_bits = {DEPTH{1'b0}};
        pending_addr = {ADDR_W{1'b0}};
        outstanding = 1'b0;
        window = 1'b0;
        countdown = 32'd0;
        o_done = 1'b0;
        o_result = {DATA_W{1'b0}};
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            data_ram[init_index] = {DATA_W{1'b0}};
        trace_wptr = {(TRACE_AW+32'd1){1'b0}};
        trace_rptr = {(TRACE_AW+32'd1){1'b0}};
        trace_phase = {TRACE_TW{1'b0}};
        for (init_index = 32'd0; init_index < TRACE_DEPTH;
             init_index = init_index + 32'd1) begin
            trace_data[init_index] = {DATA_W{1'b0}};
            trace_addr[init_index] = {ADDR_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (trace_phase == TRACE_PERIOD-32'd1)
                trace_phase <= {TRACE_TW{1'b0}};
            else
                trace_phase <= trace_phase + 1'b1;
            if (trace_push) begin
                trace_data[trace_wptr[TRACE_AW-32'd1:0]] <= i_a + i_b;
                trace_addr[trace_wptr[TRACE_AW-32'd1:0]] <= i_addr;
                trace_wptr <= trace_wptr + 1'b1;
            end
            if (trace_pop)
                trace_rptr <= trace_rptr + 1'b1;
        end
    end


    // The result interface is always accepting: o_done marks completion.
    // i_ce is a global clock enable; the deadline counts enabled cycles.
    always @(posedge clk) begin
        if (i_ce) begin
            o_done <= 1'b0;

            if (outstanding) begin
                if (countdown != 32'd0)
                    countdown <= countdown - 32'd1;

                // Return the result when its stored entry is available.
                if (valid_bits[pending_addr]) begin
                    o_result <= data_ram[pending_addr];
                    o_done <= 1'b1;
                    outstanding <= 1'b0;
                    countdown <= 32'd0;
                end
            end else if (i_valid && o_ready) begin
                case (i_cmd)
                    CMD_ADD: begin
                        data_ram[i_addr] <= i_a + i_b;
                        valid_bits[i_addr] <= 1'b1;
                        pending_addr <= i_addr;
                        outstanding <= 1'b1;
                        countdown <= 32'd2;
                    end
                    CMD_CLEAR_OPEN: begin
                        valid_bits <= {DEPTH{1'b0}};
                        window <= 1'b1;
                        o_result <= {DATA_W{1'b0}};
                        o_done <= 1'b1;
                    end
                    CMD_CLOSE: begin
                        window <= 1'b0;
                        o_result <= {DATA_W{1'b0}};
                        o_done <= 1'b1;
                    end
                    CMD_READ: begin
                        o_result <= read_word;
                        o_done <= 1'b1;
                    end
                endcase
            end
        end
    end

    always @(posedge clk)
        assert (!window || !outstanding || (countdown != 32'd0));

    always @(posedge clk)
        assert (!trace_pop ||
                (valid_bits[o_trace_addr] &&
                 (trace_data[trace_rptr[TRACE_AW-32'd1:0]] == o_trace_data)));
endmodule
