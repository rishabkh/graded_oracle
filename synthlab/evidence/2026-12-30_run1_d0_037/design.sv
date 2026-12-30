module raster_peek_queue #(
    parameter integer DEPTH = 16
) (
    input  wire       clk,
    input  wire       cmd_in_valid,
    output wire       cmd_in_ready,
    input  wire [7:0] cmd_in_word,
    output wire       cmd_out_valid,
    input  wire       cmd_out_ready,
    output wire [7:0] cmd_out_word,
    output wire [1:0] cmd_out_phase,
    input  wire [$clog2(DEPTH+1)-1:0] peek_offset,
    output wire       peek_valid,
    output wire [7:0] peek_word
);
    localparam integer ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH);
    localparam integer COUNT_W = $clog2(DEPTH+1);
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam [ADDR_W-1:0] LAST_ADDR = DEPTH-1;

    localparam [1:0] PH_IDLE    = 2'd0;
    localparam [1:0] PH_ARMED   = 2'd1;
    localparam [1:0] PH_STARTED = 2'd2;
    localparam [1:0] OP_ARM     = 2'b00;
    localparam [1:0] OP_START   = 2'b01;
    localparam [1:0] OP_FINISH  = 2'b10;

    // Every accepted word is preserved. The two extra storage bits record
    // its admission phase; they do not replace the input opcode.
    reg [9:0] storage [0:DEPTH-1];
    reg [ADDR_W-1:0] head, tail;
    reg [COUNT_W-1:0] count;
    reg [1:0] issue_phase, execute_phase;
    reg before_frame_end;

    // Unexpected opcodes remain ordinary FIFO items. They leave the phase
    // tracker unchanged rather than blocking admission or dropping a word.
    function automatic [1:0] advance_phase;
        input [1:0] phase;
        input [1:0] opcode;
        begin
            case (phase)
                PH_IDLE:
                    advance_phase = (opcode == OP_ARM)
                                  ? PH_ARMED : PH_IDLE;
                PH_ARMED:
                    advance_phase = (opcode == OP_START)
                                  ? PH_STARTED : PH_ARMED;
                PH_STARTED:
                    advance_phase = (opcode == OP_FINISH)
                                  ? PH_IDLE : PH_STARTED;
                default:
                    advance_phase = PH_IDLE;
            endcase
        end
    endfunction

    initial begin
        head = 0;
        tail = 0;
        count = 0;
        issue_phase = PH_IDLE;
        execute_phase = PH_IDLE;
        before_frame_end = 1'b1;
    end

    wire [9:0] lookahead_entry [0:DEPTH-1];
    wire [7:0] lookahead_word [0:DEPTH-1];
    wire [1:0] lookahead_phase [0:DEPTH-1];
    wire [1:0] phase_walk [0:DEPTH];
    wire [DEPTH-1:0] queue_order_ok;
    wire [DEPTH-1:0] stored_tags_legal;
    wire [COUNT_W:0] head_plus_count;
    wire [COUNT_W:0] expected_tail;

    assign head_plus_count = {1'b0, head} + {1'b0, count};
    assign expected_tail = (head_plus_count >= CAPACITY)
                         ? head_plus_count - CAPACITY : head_plus_count;
    assign phase_walk[0] = execute_phase;

    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : lookahead_lane
            localparam [COUNT_W:0] OFFSET = g;
            wire [COUNT_W:0] unwrapped_addr;
            wire [COUNT_W:0] slot_addr;

            initial storage[g] = 10'd0;

            assign unwrapped_addr = {1'b0, head} + OFFSET;
            assign slot_addr = (unwrapped_addr >= CAPACITY)
                             ? unwrapped_addr - CAPACITY : unwrapped_addr;
            assign lookahead_entry[g] = storage[slot_addr];
            assign lookahead_word[g] = lookahead_entry[g][7:0];
            assign lookahead_phase[g] = lookahead_entry[g][9:8];
            assign phase_walk[g+1] = advance_phase(
                phase_walk[g], lookahead_word[g][7:6]);
            assign queue_order_ok[g] = (count <= OFFSET)
                || (lookahead_phase[g] == phase_walk[g]);
            assign stored_tags_legal[g] =
                (storage[g][9:8] <= PH_STARTED);
        end
    endgenerate

    assign peek_valid = (peek_offset < count);
    assign peek_word = peek_valid ? lookahead_word[peek_offset] : 8'd0;
    assign cmd_out_valid = (count != 0);
    assign cmd_out_word = cmd_out_valid ? lookahead_word[0] : 8'd0;
    assign cmd_out_phase = cmd_out_valid ? lookahead_phase[0] : PH_IDLE;

    // Readiness depends only on capacity, never on the offered opcode.
    // Output validity is independent of receiver readiness.
    assign cmd_in_ready = (count < CAPACITY);

    wire push;
    wire pop;
    assign push = cmd_in_valid && cmd_in_ready;
    assign pop = cmd_out_valid && cmd_out_ready;

    // Holding cmd_in_valid and cmd_out_ready low stalls every state register.
    always @(posedge clk) begin
        case ({push, pop})
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
            default: count <= count;
        endcase

        if (push) begin
            storage[tail] <= {issue_phase, cmd_in_word};
            tail <= (tail == LAST_ADDR) ? 0 : tail + 1'b1;
            issue_phase <= advance_phase(issue_phase, cmd_in_word[7:6]);
        end

        if (pop) begin
            head <= (head == LAST_ADDR) ? 0 : head + 1'b1;
            execute_phase <= advance_phase(
                execute_phase, cmd_out_word[7:6]);
            if ((cmd_out_word[7:6] == OP_FINISH) && cmd_out_word[0])
                before_frame_end <= 1'b0;
        end
    end

    // Before the first consumed frame-end marker, a FINISH must retain
    // the same phase context at execution that it had at admission.
    always @(*) begin
        if (before_frame_end && cmd_out_valid
            && (cmd_out_word[7:6] == OP_FINISH))
            assert (execute_phase == cmd_out_phase);
    end
endmodule