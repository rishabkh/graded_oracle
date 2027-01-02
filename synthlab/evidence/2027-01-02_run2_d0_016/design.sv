module shared_command_queues #(
    parameter integer CELLS = 2,
    parameter integer QUEUES = 2,
    parameter integer WORD_W = 64,
    parameter integer PW = (CELLS > 1) ? $clog2(CELLS) : 1,
    parameter integer QW = (QUEUES > 1) ? $clog2(QUEUES) : 1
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
    output wire                  o_finish_ready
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
    assign o_finish_ready = i_ce && o_valid;

    wire arm_fire;
    wire start_fire;
    wire finish_fire;
    assign arm_fire = i_arm_valid && o_arm_ready;
    assign start_fire = i_ce && (state == IDLE) && !arm_fire &&
                        (queued_count != ZERO) && selected_valid;
    assign finish_fire = i_finish_valid && o_finish_ready;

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
