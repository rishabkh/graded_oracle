module packet_command_batch #(
    parameter integer ENTRIES = 6,
    parameter integer COUNT_BITS = $clog2(ENTRIES+1)
) (
    input wire clk, i_ce,
    input wire in_valid, in_last,
    output wire in_ready,
    input wire [31:0] in_command,
    output wire out_valid,
    input wire out_ready,
    output wire [31:0] out_command,
    output wire [ENTRIES*32-1:0] words_image,
    output reg [COUNT_BITS-1:0] count,
    output reg releasing
);
    reg [31:0] words [0:ENTRIES-1];
    wire take_in = in_valid && in_ready;
    wire take_out = i_ce && out_valid && out_ready;
    assign in_ready = i_ce && !releasing && (count < ENTRIES);
    assign out_valid = releasing && (count != 0);
    assign out_command = words[0];
    genvar entry;
    generate
        for (entry = 0; entry < ENTRIES; entry = entry + 1) begin : image
            assign words_image[entry*32 +: 32] = words[entry];
        end
    endgenerate
    integer n;
    initial begin
        count = {COUNT_BITS{1'b0}};
        releasing = 1'b0;
        for (n = 0; n < ENTRIES; n = n + 1)
            words[n] = 32'd0;
    end
    // A short final batch is released without waiting for more commands.
    always @(posedge clk) begin
        if (i_ce) begin
            if (take_in) begin
                words[count] <= in_command;
                count <= count + 1'b1;
                if (in_last || count == ENTRIES-1)
                    releasing <= 1'b1;
            end
            if (take_out) begin
                for (n = 0; n < ENTRIES-1; n = n + 1)
                    words[n] <= words[n+1];
                words[ENTRIES-1] <= 32'd0;
                count <= count - 1'b1;
                if (count == 1)
                    releasing <= 1'b0;
            end
        end
    end
endmodule

module packet_command_lifo #(
    parameter integer DEPTH = 12,
    parameter integer DISPATCH_ENTRIES = 6
) (
    input  wire        clk,
    input  wire        i_ce,
    input  wire        scope_q,
    output reg         scope_armed,
    output reg         arm_event,
    output reg         start_event,
    output reg         finish_event,
    output wire [31:0] stack_depth,
    output wire dispatch_ready,
    output wire dispatch_releasing,
    output wire [$clog2(DISPATCH_ENTRIES+1)-1:0] dispatch_count,
    output wire [DISPATCH_ENTRIES*32-1:0] dispatch_words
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

    wire dispatch_offer = draining && (sp != 32'd0);
    wire dispatch_valid;
    wire [31:0] dispatch_command;
    wire dispatch_push = dispatch_offer && dispatch_ready;
    wire dispatch_pop = i_ce && draining && dispatch_valid;
    wire [31:0] dispatch_input = dispatch_offer
        ? stack[sp - 32'd1] : 32'd0;
    packet_command_batch #(
        .ENTRIES(DISPATCH_ENTRIES)
    ) command_dispatch (
        .clk(clk), .i_ce(i_ce),
        .in_valid(dispatch_offer), .in_last(sp == 32'd1),
        .in_ready(dispatch_ready), .in_command(dispatch_input),
        .out_valid(dispatch_valid), .out_ready(draining),
        .out_command(dispatch_command), .words_image(dispatch_words),
        .count(dispatch_count), .releasing(dispatch_releasing)
    );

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
                if (dispatch_push)
                    sp <= sp - 32'd1;
                if (dispatch_pop && sp == 32'd0 && dispatch_count == 1)
                    draining <= 1'b0;

                // The monitor records ordered milestones, rather than
                // declaring every FINISH command to be successful.
                if (dispatch_pop) begin
                case (dispatch_command)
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
    end

    // One chain-precedence property, scoped after the first Q:
    // START requires ARM, and FINISH requires the ordered ARM/START history.
    always @(posedge clk) begin
        if (scope_armed && past_valid)
            assert ((!$rose(start_event) || protocol_state == ST_STARTED) &&
                    (!$rose(finish_event) || protocol_state == ST_COMPLETE));
    end
endmodule
