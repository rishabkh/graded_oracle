module command_completion_trace #(
    parameter integer DEPTH = 5,
    parameter integer WORD_W = 64,
    parameter integer QW = 1,
    parameter integer CW = (DEPTH > 0) ? $clog2(DEPTH + 1) : 1,
    parameter integer BW = (WORD_W > 1) ? $clog2(WORD_W) : 1
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [WORD_W-1:0]     i_data,
    input  wire [QW-1:0]         i_queue,
    output wire                  o_valid,
    output wire                  o_bit,
    output wire [QW-1:0]         o_queue,
    output wire                  o_first,
    output wire                  o_last,
    output wire [CW-1:0]         o_pending,
    output wire [WORD_W-1:0]     o_completed
);
    reg [WORD_W-1:0] storage_data [0:DEPTH-1];
    reg [QW-1:0] storage_queue [0:DEPTH-1];
    reg [CW-1:0] pending;
    reg busy;
    reg [WORD_W-1:0] shift_word;
    reg [QW-1:0] frame_queue;
    reg [BW-1:0] bit_index;
    reg [WORD_W-1:0] completed;

    // The trace sink samples valid bits on enabled clock edges.
    assign o_ready = i_ce && (pending < CW'(DEPTH));
    assign o_valid = busy;
    assign o_bit = shift_word[0];
    assign o_queue = frame_queue;
    assign o_first = busy && (bit_index == BW'(0));
    assign o_last = busy && (bit_index == BW'(WORD_W - 1));
    assign o_pending = pending;
    assign o_completed = completed;

    wire push, load, retire;
    wire [CW-1:0] append_slot;
    assign push = i_valid && o_ready;
    assign load = i_ce && !busy && (pending != CW'(0));
    assign retire = i_ce && o_last;
    assign append_slot = pending - CW'(load);

    initial begin
        pending = CW'(0);
        busy = 1'b0;
        shift_word = WORD_W'(0);
        frame_queue = QW'(0);
        bit_index = BW'(0);
        completed = WORD_W'(0);
        for (integer k = 0; k < DEPTH; k = k + 1) begin
            storage_data[k] = WORD_W'(0);
            storage_queue[k] = QW'(0);
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case ({push, load})
                2'b10: pending <= pending + CW'(1);
                2'b01: pending <= pending - CW'(1);
            endcase

            if (load) begin
                shift_word <= storage_data[0];
                frame_queue <= storage_queue[0];
                bit_index <= BW'(0);
                busy <= 1'b1;
                for (integer k = 0; k < DEPTH - 1; k = k + 1) begin
                    storage_data[k] <= storage_data[k + 1];
                    storage_queue[k] <= storage_queue[k + 1];
                end
            end else if (busy) begin
                if (o_last) begin
                    busy <= 1'b0;
                    bit_index <= BW'(0);
                end else begin
                    shift_word <= shift_word >> 1;
                    bit_index <= bit_index + BW'(1);
                end
            end

            // Appending after compaction also handles a simultaneous load.
            if (push) begin
                storage_data[append_slot] <= i_data;
                storage_queue[append_slot] <= i_queue;
            end
            if (retire)
                completed <= completed + WORD_W'(1);
        end
    end
endmodule

module shared_command_queues #(
    parameter integer CELLS = 2,
    parameter integer QUEUES = 2,
    parameter integer WORD_W = 64,
    parameter integer PW = (CELLS > 1) ? $clog2(CELLS) : 1,
    parameter integer QW = (QUEUES > 1) ? $clog2(QUEUES) : 1,
    parameter integer TRACE_DEPTH = 5,
    parameter integer TRACE_CW = (TRACE_DEPTH > 0) ? $clog2(TRACE_DEPTH + 1) : 1
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_scope_open,
    input  wire                  i_scope_close,

    input  wire                  i_arm_valid,
    output wire                  o_arm_ready,
    input  wire [WORD_W-1:0]     i_arm_data,
    input  wire [QW-1:0]         i_arm_queue,

    output wire                  o_valid,
    output wire [WORD_W-1:0]     o_data,
    output wire [QW-1:0]         o_queue,
    input  wire                  i_finish_valid,
    output wire                  o_finish_ready,
    output wire                  o_trace_valid,
    output wire                  o_trace_bit,
    output wire [QW-1:0]         o_trace_queue,
    output wire                  o_trace_first,
    output wire                  o_trace_last,
    output wire [TRACE_CW-1:0]   o_trace_pending,
    output wire [WORD_W-1:0]     o_trace_completed
);
    // Supported geometries use power-of-two CELLS and QUEUES, both >= 2.
    // The defaults provide two cells shared by two logical command FIFOs.
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] CAPACITY = WORD_W'(CELLS);

    typedef enum logic [0:0] {
        IDLE = 1'b0,
        STARTED = 1'b1
    } state_t;
    state_t state;

    reg [WORD_W-1:0] payload [0:CELLS-1];
    reg [PW-1:0] next_cell [0:CELLS-1];
    reg [PW-1:0] q_head [0:QUEUES-1];
    reg [PW-1:0] q_tail [0:QUEUES-1];
    reg [QUEUES-1:0] q_nonempty;
    reg [PW-1:0] free_head;
    reg [PW-1:0] active_cell;
    reg [QW-1:0] active_queue;
    reg [QW-1:0] round_robin;

    reg [WORD_W-1:0] free_count;
    reg [WORD_W-1:0] queued_count;
    reg [WORD_W-1:0] arm_count;
    reg [WORD_W-1:0] start_count;
    reg [WORD_W-1:0] finish_count;
    reg window;
    reg pv;

    reg selected_valid;
    reg [QW-1:0] selected_queue;

    initial begin
        state = IDLE;
        free_head = PW'(0);
        active_cell = PW'(0);
        active_queue = QW'(0);
        round_robin = QW'(0);
        q_nonempty = {QUEUES{1'b0}};
        free_count = CAPACITY;
        queued_count = ZERO;
        arm_count = ZERO;
        start_count = ZERO;
        finish_count = ZERO;
        window = 1'b0;
        pv = 1'b0;
        for (integer k = 0; k < CELLS; k = k + 1) begin
            payload[k] = ZERO;
            next_cell[k] = PW'((k + 1) % CELLS);
        end
        for (integer k = 0; k < QUEUES; k = k + 1) begin
            q_head[k] = PW'(0);
            q_tail[k] = PW'(0);
        end
    end

    always @(*) begin
        selected_valid = 1'b0;
        selected_queue = round_robin;
        for (integer j = 0; j < QUEUES; j = j + 1) begin
            if (!selected_valid &&
                q_nonempty[(int'(round_robin) + j) % QUEUES]) begin
                selected_valid = 1'b1;
                selected_queue = QW'((int'(round_robin) + j) % QUEUES);
            end
        end
    end

    assign o_arm_ready = i_ce && (state == IDLE) &&
                         (free_count != ZERO);

    // Data is advertised without waiting for a receiver request. The receiver
    // consumes it through the finish-request valid/ready channel below.
    // Thus clock-disable can lower request-ready without dropping data-valid.
    assign o_valid = (state == STARTED);
    assign o_data = payload[active_cell];
    assign o_queue = active_queue;
    wire trace_ready;
    wire trace_offer;
    assign trace_offer = i_finish_valid && o_valid;
    assign o_finish_ready = o_valid && trace_ready;

    command_completion_trace #(
        .DEPTH(TRACE_DEPTH), .WORD_W(WORD_W),
        .QW(QW), .CW(TRACE_CW)
    ) completion_trace (
        .clk(clk), .i_ce(i_ce),
        .i_valid(trace_offer), .o_ready(trace_ready),
        .i_data(o_data), .i_queue(o_queue),
        .o_valid(o_trace_valid), .o_bit(o_trace_bit),
        .o_queue(o_trace_queue),
        .o_first(o_trace_first), .o_last(o_trace_last),
        .o_pending(o_trace_pending),
        .o_completed(o_trace_completed)
    );

    wire arm_fire;
    wire start_fire;
    wire finish_fire;
    assign arm_fire = i_arm_valid && o_arm_ready;
    assign start_fire = i_ce && (state == IDLE) && !arm_fire &&
                        (queued_count != ZERO) && selected_valid;
    assign finish_fire = i_finish_valid && o_finish_ready;

    // A completed trace frame must retire a recorded command finish.
    always @(posedge clk) begin
        if (pv && i_ce && o_trace_valid && o_trace_last)
            assert (((finish_count - o_trace_completed) != ZERO) &&
                    ((finish_count - o_trace_completed) <= WORD_W'(TRACE_DEPTH + 1)));
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            // Enabled open/close events delimit the persistent scope.
            // Closing wins if both events arrive together.
            if (i_scope_close)
                window <= 1'b0;
            else if (i_scope_open)
                window <= 1'b1;

            case (state)
                IDLE: begin
                    if (arm_fire) begin
                        // ARM: allocate a free cell and append it to a FIFO.
                        payload[free_head] <= i_arm_data;
                        free_head <= next_cell[free_head];
                        free_count <= free_count - ONE;
                        queued_count <= queued_count + ONE;
                        arm_count <= arm_count + ONE;

                        if (q_nonempty[i_arm_queue]) begin
                            next_cell[q_tail[i_arm_queue]] <= free_head;
                            q_tail[i_arm_queue] <= free_head;
                        end else begin
                            q_head[i_arm_queue] <= free_head;
                            q_tail[i_arm_queue] <= free_head;
                            q_nonempty[i_arm_queue] <= 1'b1;
                        end
                    end else if (start_fire) begin
                        // START: remove the selected head, retaining its cell
                        // until the receiver accepts the finish handshake.
                        active_cell <= q_head[selected_queue];
                        active_queue <= selected_queue;
                        if (q_head[selected_queue] == q_tail[selected_queue])
                            q_nonempty[selected_queue] <= 1'b0;
                        else
                            q_head[selected_queue] <=
                                next_cell[q_head[selected_queue]];
                        round_robin <= selected_queue + QW'(1);
                        queued_count <= queued_count - ONE;
                        start_count <= start_count + ONE;
                        state <= STARTED;
                    end
                end

                STARTED: begin
                    if (finish_fire) begin
                        // FINISH: return the retained cell to the free list.
                        next_cell[active_cell] <= free_head;
                        free_head <= active_cell;
                        free_count <= free_count + ONE;
                        finish_count <= finish_count + ONE;
                        state <= IDLE;
                    end
                end
            endcase
        end
    end

    // Chain precedence, checked about the preceding cycle inside the scope:
    // a finish had one unmatched START and an unmatched ARM before it.
    // Counter differences are modular, so lifetime counter wrap is harmless.
    always @(posedge clk) begin
        if (pv && window && $past(window && finish_fire))
            assert ((($past(start_count) - $past(finish_count)) == ONE) &&
                    (($past(arm_count) - $past(finish_count)) != ZERO));
    end
endmodule
