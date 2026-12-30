module interrupt_request_queue #(
    parameter integer WORD_WIDTH = 64,
    parameter integer DEPTH = 7
) (
    input wire clk,
    input wire i_enable,
    input wire i_valid,
    output wire o_ready,
    input wire [WORD_WIDTH-1:0] i_vector,
    input wire i_retire,
    output wire o_valid,
    output wire [WORD_WIDTH-1:0] o_vector,
    output reg [$clog2(DEPTH)-1:0] o_read,
    output reg [$clog2(DEPTH)-1:0] o_write,
    output reg [$clog2(DEPTH+1)-1:0] o_count
);
    localparam integer PTR_WIDTH = $clog2(DEPTH);
    localparam integer LEVEL_WIDTH = $clog2(DEPTH+1);
    reg [WORD_WIDTH-1:0] entries [0:DEPTH-1];
    wire push, pop;
    integer k;

    assign o_ready = i_enable && (o_count < DEPTH);
    assign o_valid = (o_count != 0);
    assign o_vector = entries[o_read];
    assign push = i_valid && o_ready;
    assign pop = i_enable && i_retire && o_valid;

    initial begin
        o_read = {PTR_WIDTH{1'b0}};
        o_write = {PTR_WIDTH{1'b0}};
        o_count = {LEVEL_WIDTH{1'b0}};
        for (k = 0; k < DEPTH; k = k + 1)
            entries[k] = {WORD_WIDTH{1'b0}};
    end

    always @(posedge clk) begin
        if (i_enable) begin
            if (push) begin
                entries[o_write] <= i_vector;
                if (o_write == DEPTH-1)
                    o_write <= {PTR_WIDTH{1'b0}};
                else
                    o_write <= o_write + 1'b1;
            end
            if (pop) begin
                if (o_read == DEPTH-1)
                    o_read <= {PTR_WIDTH{1'b0}};
                else
                    o_read <= o_read + 1'b1;
            end
            case ({push, pop})
                2'b10: o_count <= o_count + 1'b1;
                2'b01: o_count <= o_count - 1'b1;
                default: o_count <= o_count;
            endcase
        end
    end
endmodule

module interrupt_chain_moderator #(
    parameter integer WORD_WIDTH = 64,
    parameter integer COUNT_WIDTH = 64,
    parameter [COUNT_WIDTH-1:0] MIN_INTERVAL = 64'd4,
    parameter integer REQ_DEPTH = 7
) (
    input  wire                  clk,
    input  wire                  i_enable,
    input  wire                  i_req_valid,
    output wire                  o_req_ready,
    input  wire [WORD_WIDTH-1:0]  i_req_vector,
    input  wire                  i_scope_begin,
    input  wire                  i_scope_end,
    output wire                  o_irq,
    output wire [WORD_WIDTH-1:0]  o_irq_vector,
    output wire                  o_deferred,
    output wire [$clog2(REQ_DEPTH+1)-1:0] o_queued
);

    localparam [COUNT_WIDTH-1:0] COUNT_ZERO = {COUNT_WIDTH{1'b0}};
    localparam [COUNT_WIDTH-1:0] COUNT_ONE = {{(COUNT_WIDTH-1){1'b0}}, 1'b1};

    typedef enum logic [1:0] {
        IDLE     = 2'b00,
        DEFERRED = 2'b01,
        STARTED  = 2'b10
    } state_t;

    state_t state;
    reg [COUNT_WIDTH-1:0] cooldown;
    reg [WORD_WIDTH-1:0] vector_reg;
    reg deferred_pending;
    reg arm_seen;
    reg start_seen;
    reg start_event;
    reg finish_event;
    reg scope_open;

    localparam integer REQ_PTR_WIDTH = $clog2(REQ_DEPTH);
    localparam integer REQ_LEVEL_WIDTH = $clog2(REQ_DEPTH+1);
    wire [WORD_WIDTH-1:0] req_head;
    wire [REQ_LEVEL_WIDTH-1:0] req_count;
    wire [REQ_PTR_WIDTH-1:0] req_read, req_write;
    wire req_valid, req_retire;

    initial begin
        state = IDLE;
        cooldown = COUNT_ZERO;
        vector_reg = {WORD_WIDTH{1'b0}};
        deferred_pending = 1'b0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        start_event = 1'b0;
        finish_event = 1'b0;
        scope_open = 1'b0;
    end

    assign req_retire = i_enable && (state == STARTED);
    assign o_queued = req_count;
    interrupt_request_queue #(
        .WORD_WIDTH(WORD_WIDTH), .DEPTH(REQ_DEPTH)
    ) pending_requests (
        .clk(clk), .i_enable(i_enable),
        .i_valid(i_req_valid), .o_ready(o_req_ready), .i_vector(i_req_vector),
        .i_retire(req_retire), .o_valid(req_valid), .o_vector(req_head),
        .o_read(req_read), .o_write(req_write), .o_count(req_count)
    );

    // Keep each queued descriptor reserved until interrupt completion.
    assign o_deferred = deferred_pending;
    assign o_irq = finish_event;
    assign o_irq_vector = vector_reg;

    // Interrupt delivery is autonomous after acceptance. The processor-facing
    // interrupt is a level, stretched whenever the common enable is low.
    always @(posedge clk) begin
        if (i_enable) begin
            if (i_scope_end)
                scope_open <= 1'b0;
            else if (i_scope_begin)
                scope_open <= 1'b1;

            start_event <= 1'b0;
            finish_event <= 1'b0;

            if (cooldown != COUNT_ZERO)
                cooldown <= cooldown - COUNT_ONE;

            case (state)
                IDLE: begin
                    // Retire the previous descriptor's ordering evidence.
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    deferred_pending <= 1'b0;

                    if (req_valid) begin
                        vector_reg <= req_head;
                        arm_seen <= 1'b1;
                        deferred_pending <= 1'b1;
                        state <= DEFERRED;
                    end
                end

                DEFERRED: begin
                    // Arming precedes starting; cooldown needs no new request.
                    if (cooldown == COUNT_ZERO) begin
                        deferred_pending <= 1'b0;
                        start_seen <= 1'b1;
                        start_event <= 1'b1;
                        state <= STARTED;
                    end
                end

                STARTED: begin
                    // Finish presents the interrupt and restarts moderation.
                    // Keep the descriptor's evidence through this event.
                    finish_event <= 1'b1;
                    cooldown <= MIN_INTERVAL;
                    state <= IDLE;
                end

                default: begin
                    state <= IDLE;
                    deferred_pending <= 1'b0;
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                end
            endcase
        end
    end

    always @(posedge clk) begin
        if (start_event) begin
            assert ((req_count != 0) && (vector_reg == req_head));
        end
    end

    // Scoped chain precedence: arm before start, then start before finish.
    always @(posedge clk) begin
        if (scope_open) begin
            assert (!(start_event || finish_event) || arm_seen);
            assert (!finish_event || start_seen);
        end
    end

endmodule