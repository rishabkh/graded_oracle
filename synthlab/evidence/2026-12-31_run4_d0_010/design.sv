module packet_command_lifo #(
    parameter integer DEPTH = 12
) (
    input  wire        clk,
    input  wire        i_ce,
    input  wire        scope_q,
    output reg         scope_armed,
    output reg         arm_event,
    output reg         start_event,
    output reg         finish_event,
    output wire [31:0] stack_depth
);
    // DEPTH is positive. Commands are generated internally, so there is
    // no request interface or receiver handshake. i_ce freezes everything.
    localparam [31:0] CAPACITY = DEPTH;
    localparam [31:0] OP_ARM    = 32'd1;
    localparam [31:0] OP_START  = 32'd2;
    localparam [31:0] OP_FINISH = 32'd3;

    localparam [31:0] ST_IDLE     = 32'd0;
    localparam [31:0] ST_ARMED    = 32'd1;
    localparam [31:0] ST_STARTED  = 32'd2;
    localparam [31:0] ST_COMPLETE = 32'd3;
    localparam [31:0] ST_ERROR    = 32'd4;

    reg [31:0] stack [0:DEPTH-1];
    // sp addresses the next free word; a pop reads stack[sp-1].
    reg [31:0] sp;
    reg draining;
    reg [31:0] protocol_state;
    reg past_valid;

    assign stack_depth = sp;

    // Build a reversed command script. Popping it produces repeating
    // ARM, START, FINISH groups, with a possible partial final group.
    wire [31:0] push_position;
    wire [31:0] push_command;
    assign push_position = (CAPACITY - 32'd1 - sp) % 32'd3;
    assign push_command = (push_position == 32'd0) ? OP_ARM :
                          (push_position == 32'd1) ? OP_START : OP_FINISH;

    // Structural description of the occupied stack prefix.
    wire [DEPTH-1:0] stack_slot_ok;
    genvar slot;
    generate
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin : stack_layout
            localparam [31:0] SLOT_INDEX = slot;
            localparam [31:0] POSITION =
                (CAPACITY - 32'd1 - SLOT_INDEX) % 32'd3;
            localparam [31:0] COMMAND =
                (POSITION == 32'd0) ? OP_ARM :
                (POSITION == 32'd1) ? OP_START : OP_FINISH;
            assign stack_slot_ok[slot] =
                (sp <= SLOT_INDEX) || (stack[slot] == COMMAND);
        end
    endgenerate

    integer init_index;
    initial begin
        sp = 32'd0;
        draining = 1'b0;
        protocol_state = ST_IDLE;
        past_valid = 1'b0;
        scope_armed = 1'b0;
        arm_event = 1'b0;
        start_event = 1'b0;
        finish_event = 1'b0;
        for (init_index = 0; init_index < DEPTH; init_index = init_index + 1)
            stack[init_index] = 32'd0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;
            // Q is an enabled observation of scope_q; this latch never clears.
            if (scope_q)
                scope_armed <= 1'b1;

            arm_event <= 1'b0;
            start_event <= 1'b0;
            finish_event <= 1'b0;

            if (!draining) begin
                stack[sp] <= push_command;
                sp <= sp + 32'd1;
                protocol_state <= ST_IDLE;
                if (sp == CAPACITY - 32'd1)
                    draining <= 1'b1;
            end else begin
                sp <= sp - 32'd1;
                if (sp == 32'd1)
                    draining <= 1'b0;

                // The monitor records ordered milestones, rather than
                // declaring every FINISH command to be successful.
                case (stack[sp - 32'd1])
                    OP_ARM: begin
                        arm_event <= 1'b1;
                        protocol_state <= ST_ARMED;
                    end
                    OP_START: begin
                        start_event <= 1'b1;
                        protocol_state <= (protocol_state == ST_ARMED)
                            ? ST_STARTED : ST_ERROR;
                    end
                    OP_FINISH: begin
                        finish_event <= 1'b1;
                        protocol_state <= (protocol_state == ST_STARTED)
                            ? ST_COMPLETE : ST_ERROR;
                    end
                    default: begin
                        protocol_state <= ST_ERROR;
                    end
                endcase
            end
        end
    end

    // One chain-precedence property, scoped after the first Q:
    // START requires ARM, and FINISH requires the ordered ARM/START history.
    always @(posedge clk) begin
        if (scope_armed && past_valid)
            assert ((!$rose(start_event) || protocol_state == ST_STARTED) &&
                    (!$rose(finish_event) || protocol_state == ST_COMPLETE));
    end
endmodule
