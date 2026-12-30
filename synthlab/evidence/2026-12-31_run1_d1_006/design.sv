module stream_return_stack #(
    parameter integer DEPTH = 16,
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer ACK_DEPTH = 4
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  i_scope_open,
    input  wire                  i_scope_close,
    input  wire                  i_cmd_valid,
    input  wire                  i_cmd_is_return,
    input  wire [DATA_W-1:0]     i_call_address,
    output wire                  o_cmd_ready,
    output wire                  o_rsp_valid,
    input  wire                  i_rsp_ready,
    output wire                  o_rsp_is_return,
    output wire [DATA_W-1:0]     o_rsp_address,
    output wire [COUNT_W-1:0]    o_rsp_slot,
    output wire [$clog2(ACK_DEPTH):0] o_queued_calls
);
    localparam [COUNT_W-1:0] ZERO_COUNT = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE_COUNT = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] DEPTH_COUNT = DEPTH;
    localparam [COUNT_W-1:0] LAST_COUNT = DEPTH_COUNT - ONE_COUNT;
    localparam [COUNT_W:0] DEPTH_EXT = {1'b0, DEPTH_COUNT};
    localparam integer ACK_AW = (ACK_DEPTH > 1) ? $clog2(ACK_DEPTH) : 1;
    localparam integer ACK_PTR_W = ACK_AW + 1;
    localparam integer SLOT_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam [ACK_AW-1:0] ACK_LAST = ACK_DEPTH - 1;
    localparam [ACK_PTR_W-1:0] ACK_CAPACITY = ACK_DEPTH;

    reg [DATA_W-1:0] address_stack [0:DEPTH-1];
    // Next-free address, wrapping at the physical storage boundary.
    reg [COUNT_W-1:0] top;
    reg [COUNT_W-1:0] used;
    reg [COUNT_W-1:0] free_slots;
    reg window;
    reg past_valid;
    reg push_event;
    reg rsp_pending;
    reg rsp_is_return;
    reg [DATA_W-1:0] rsp_address;
    reg [SLOT_W-1:0] rsp_slot;
    reg [DATA_W-1:0] ack_address [0:ACK_DEPTH-1];
    reg [SLOT_W-1:0] ack_slot [0:ACK_DEPTH-1];
    reg [ACK_PTR_W-1:0] ack_read;
    reg [ACK_PTR_W-1:0] ack_write;

    wire [COUNT_W-1:0] pop_index;
    wire response_space;
    wire take_command;
    wire take_call;
    wire take_return;
    wire [ACK_AW-1:0] ack_read_index;
    wire [ACK_AW-1:0] ack_write_index;
    wire [ACK_PTR_W-1:0] ack_count;
    wire ack_empty;
    wire ack_full;
    wire ack_pop;
    reg issue_response;
    reg issue_is_return;
    reg [DATA_W-1:0] issue_address;
    reg [SLOT_W-1:0] issue_slot;

    assign pop_index = (top == ZERO_COUNT) ? LAST_COUNT : (top - ONE_COUNT);
    assign response_space = !rsp_pending || i_rsp_ready;

    // Both interfaces transfer only on enabled cycles.
    assign o_cmd_ready = i_ce &&
                         (i_cmd_is_return ? (ack_empty && response_space &&
                                             (used != ZERO_COUNT))
                                          : (!ack_full && (free_slots != ZERO_COUNT)));
    assign take_command = i_cmd_valid && o_cmd_ready;
    assign take_call = take_command && !i_cmd_is_return;
    assign take_return = take_command && i_cmd_is_return;
    assign ack_read_index = ack_read[ACK_AW-1:0];
    assign ack_write_index = ack_write[ACK_AW-1:0];
    assign ack_empty = (ack_read == ack_write);
    assign ack_full = (ack_read[ACK_AW] != ack_write[ACK_AW]) &&
                      (ack_read_index == ack_write_index);
    assign ack_count = (ack_write[ACK_AW] == ack_read[ACK_AW]) ?
                       ({1'b0, ack_write_index} - {1'b0, ack_read_index}) :
                       (ACK_CAPACITY - {1'b0, ack_read_index} + {1'b0, ack_write_index});
    assign ack_pop = i_ce && !ack_empty && response_space;

    assign o_rsp_valid = i_ce && rsp_pending;
    assign o_rsp_is_return = rsp_is_return;
    assign o_rsp_address = rsp_address;
    assign o_rsp_slot = rsp_slot;
    assign o_queued_calls = ack_count;

    always @(*) begin
        issue_response = 1'b0;
        issue_is_return = 1'b0;
        issue_address = {DATA_W{1'b0}};
        issue_slot = {SLOT_W{1'b0}};
        if (ack_pop) begin
            issue_response = 1'b1;
            issue_address = ack_address[ack_read_index];
            issue_slot = ack_slot[ack_read_index];
        end else if (take_return) begin
            issue_response = 1'b1;
            issue_is_return = 1'b1;
            issue_address = address_stack[pop_index];
            issue_slot = pop_index[SLOT_W-1:0];
        end
    end

    initial begin
        top = ZERO_COUNT;
        used = ZERO_COUNT;
        free_slots = DEPTH_COUNT;
        window = 1'b0;
        past_valid = 1'b0;
        push_event = 1'b0;
        rsp_pending = 1'b0;
        rsp_is_return = 1'b0;
        rsp_address = {DATA_W{1'b0}};
        rsp_slot = {SLOT_W{1'b0}};
        ack_read = {ACK_PTR_W{1'b0}};
        ack_write = {ACK_PTR_W{1'b0}};
        for (integer j = 0; j < ACK_DEPTH; j = j + 1) begin
            ack_address[j] = {DATA_W{1'b0}};
            ack_slot[j] = {SLOT_W{1'b0}};
        end
        for (integer j = 0; j < DEPTH; j = j + 1)
            address_stack[j] = {DATA_W{1'b0}};
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            top <= ZERO_COUNT;
            used <= ZERO_COUNT;
            free_slots <= DEPTH_COUNT;
            window <= 1'b0;
            past_valid <= 1'b0;
            push_event <= 1'b0;
            rsp_pending <= 1'b0;
            rsp_is_return <= 1'b0;
            rsp_address <= {DATA_W{1'b0}};
            rsp_slot <= {SLOT_W{1'b0}};
            for (integer j = 0; j < DEPTH; j = j + 1)
                address_stack[j] <= {DATA_W{1'b0}};
        end else if (i_ce) begin
            past_valid <= 1'b1;
            push_event <= take_call;

            if (i_scope_close)
                window <= 1'b0;
            else if (i_scope_open)
                window <= 1'b1;

            if (rsp_pending && i_rsp_ready)
                rsp_pending <= 1'b0;

            if (issue_response) begin
                rsp_pending <= 1'b1;
                rsp_is_return <= issue_is_return;
                rsp_address <= issue_address;
                rsp_slot <= issue_slot;
            end

            // Calls queue their acknowledgement; returns wait until
            // earlier call receipts have reached the response stage.
            if (take_command) begin
                if (i_cmd_is_return) begin
                    top <= pop_index;
                    used <= used - ONE_COUNT;
                    free_slots <= free_slots + ONE_COUNT;
                end else begin
                    address_stack[top] <= i_call_address;
                    top <= (top == LAST_COUNT) ? ZERO_COUNT : (top + ONE_COUNT);
                    used <= used + ONE_COUNT;
                    free_slots <= free_slots - ONE_COUNT;
                end
            end
        end
    end

    always @(posedge clk) begin
        if (past_valid && window && $rose(push_event))
            assert (used <= DEPTH_COUNT);
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ack_read <= {ACK_PTR_W{1'b0}};
            ack_write <= {ACK_PTR_W{1'b0}};
            for (integer j = 0; j < ACK_DEPTH; j = j + 1) begin
                ack_address[j] <= {DATA_W{1'b0}};
                ack_slot[j] <= {SLOT_W{1'b0}};
            end
        end else if (i_ce) begin
            if (take_call) begin
                ack_address[ack_write_index] <= i_call_address;
                ack_slot[ack_write_index] <= top[SLOT_W-1:0];
                if (ack_write_index == ACK_LAST) begin
                    ack_write[ACK_AW-1:0] <= {ACK_AW{1'b0}};
                    ack_write[ACK_AW] <= !ack_write[ACK_AW];
                end else
                    ack_write <= ack_write + 1'b1;
            end
            if (ack_pop) begin
                if (ack_read_index == ACK_LAST) begin
                    ack_read[ACK_AW-1:0] <= {ACK_AW{1'b0}};
                    ack_read[ACK_AW] <= !ack_read[ACK_AW];
                end else
                    ack_read <= ack_read + 1'b1;
            end
        end
    end

    always @(posedge clk) begin
        if (past_valid && ack_pop)
            assert (ack_address[ack_read_index] == address_stack[ack_slot[ack_read_index]]);
    end
endmodule