module connector_toggle_bridge #(
    parameter integer DATA_W = 64,
    parameter integer ADDR_W = 64,
    parameter integer COUNT_W = 64,
    parameter integer QUEUE_DEPTH = 5
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_command,
    input  wire                  i_write,
    input  wire [ADDR_W-1:0]     i_address,
    input  wire [DATA_W-1:0]     i_write_data,
    output wire                  o_busy,
    output wire                  o_reply_valid,
    output wire [DATA_W-1:0]     o_read_data,
    output wire [DATA_W-1:0]     o_connector_word,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] o_queued,
    output wire [DATA_W-1:0]     o_planned_word
);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [ADDR_W-1:0] CONNECTOR_ADDRESS = {ADDR_W{1'b0}};
    localparam [DATA_W-1:0] DATA_ZERO = {DATA_W{1'b0}};
    localparam integer QUEUE_INDEX_W = $clog2(QUEUE_DEPTH);
    localparam integer QUEUE_PTR_W = QUEUE_INDEX_W + 1;
    localparam integer QUEUE_COUNT_W = $clog2(QUEUE_DEPTH+1);
    localparam [QUEUE_INDEX_W-1:0] QUEUE_LAST = QUEUE_DEPTH-1;
    localparam [QUEUE_COUNT_W-1:0] QUEUE_SIZE = QUEUE_DEPTH;

    // One clock models the two logical bridge domains.
    // Commands are accepted only when o_busy is low. Replies have no
    // backpressure input and do not require another command to progress.
    reg req_toggle;
    reg req_meta;
    reg req_sync;
    reg rsp_toggle;
    reg rsp_meta;
    reg rsp_sync;
    reg response_seen;

    reg [DATA_W-1:0] held_write_data;
    reg [DATA_W-1:0] connector_word;
    reg [DATA_W-1:0] rsp_data_hold;
    reg [DATA_W-1:0] reply_data;
    reg reply_valid;
    reg [COUNT_W-1:0] outstanding;
    reg before_first_response;
    reg [DATA_W-1:0] queued_word [0:QUEUE_DEPTH-1];
    reg [DATA_W-1:0] queued_reply [0:QUEUE_DEPTH-1];
    reg [DATA_W-1:0] planned_word;
    reg [DATA_W-1:0] held_reply;
    reg [QUEUE_PTR_W-1:0] queue_read;
    reg [QUEUE_PTR_W-1:0] queue_write;
    reg [QUEUE_PTR_W-1:0] queue_read_next;
    reg [QUEUE_PTR_W-1:0] queue_write_next;
    reg [DATA_W-1:0] enqueue_word;
    reg [DATA_W-1:0] enqueue_reply;
    integer queue_init;

    wire source_busy = (req_toggle != response_seen);
    wire [QUEUE_INDEX_W-1:0] queue_rindex = queue_read[QUEUE_INDEX_W-1:0];
    wire [QUEUE_INDEX_W-1:0] queue_windex = queue_write[QUEUE_INDEX_W-1:0];
    wire queue_empty = (queue_read == queue_write);
    wire queue_full = (queue_rindex == queue_windex)
                   && (queue_read[QUEUE_INDEX_W] != queue_write[QUEUE_INDEX_W]);
    wire enqueue_command = i_ce && i_command && !queue_full;
    wire accept_command = i_ce && !queue_empty && !source_busy;
    wire [QUEUE_INDEX_W-1:0] queue_last =
        (queue_windex == {QUEUE_INDEX_W{1'b0}}) ? QUEUE_LAST :
        queue_windex - 1'b1;
    wire [QUEUE_COUNT_W-1:0] queue_used =
        (queue_write[QUEUE_INDEX_W] == queue_read[QUEUE_INDEX_W]) ?
        (queue_windex - queue_rindex) :
        (QUEUE_SIZE - queue_rindex + queue_windex);
    wire response_arrived = (rsp_sync != response_seen);

    assign o_busy = !i_ce || queue_full;
    assign o_reply_valid = reply_valid;
    assign o_read_data = reply_data;
    assign o_connector_word = connector_word;
    assign o_queued = queue_used;
    assign o_planned_word = planned_word;

    // Resolve reads against all earlier accepted writes, not just commits.
    always @(*) begin
        enqueue_word = planned_word;
        enqueue_reply = DATA_ZERO;
        if (i_address == CONNECTOR_ADDRESS) begin
            enqueue_reply = planned_word;
            if (i_write)
                enqueue_word = i_write_data;
        end
        queue_read_next = queue_read + 1'b1;
        if (queue_rindex == QUEUE_LAST)
            queue_read_next = {!queue_read[QUEUE_INDEX_W],
                               {QUEUE_INDEX_W{1'b0}}};
        queue_write_next = queue_write + 1'b1;
        if (queue_windex == QUEUE_LAST)
            queue_write_next = {!queue_write[QUEUE_INDEX_W],
                                {QUEUE_INDEX_W{1'b0}}};
    end

    initial begin
        req_toggle = 1'b0;
        req_meta = 1'b0;
        req_sync = 1'b0;
        rsp_toggle = 1'b0;
        rsp_meta = 1'b0;
        rsp_sync = 1'b0;
        response_seen = 1'b0;
        held_write_data = DATA_ZERO;
        connector_word = DATA_ZERO;
        rsp_data_hold = DATA_ZERO;
        reply_data = DATA_ZERO;
        reply_valid = 1'b0;
        outstanding = COUNT_ZERO;
        before_first_response = 1'b1;
        queue_read = {QUEUE_PTR_W{1'b0}};
        queue_write = {QUEUE_PTR_W{1'b0}};
        planned_word = DATA_ZERO;
        held_reply = DATA_ZERO;
        for (queue_init = 0; queue_init < QUEUE_DEPTH; queue_init = queue_init + 1) begin
            queued_word[queue_init] = DATA_ZERO;
            queued_reply[queue_init] = DATA_ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // Request and response toggle synchronizers.
            req_meta <= req_toggle;
            req_sync <= req_meta;
            rsp_meta <= rsp_toggle;
            rsp_sync <= rsp_meta;
            reply_valid <= 1'b0;

            // Source-side holding registers remain stable while busy.
            if (accept_command) begin
                held_write_data <= queued_word[queue_rindex];
                held_reply <= queued_reply[queue_rindex];
                queue_read <= queue_read_next;
                req_toggle <= !req_toggle;
            end

            if (enqueue_command) begin
                queued_word[queue_windex] <= enqueue_word;
                queued_reply[queue_windex] <= enqueue_reply;
                planned_word <= enqueue_word;
                queue_write <= queue_write_next;
            end

            // Destination-side register access. Writes return the old word;
            // unmapped addresses return zero and do not modify the register.
            if (req_sync != rsp_toggle) begin
                rsp_data_hold <= held_reply;
                connector_word <= held_write_data;
                rsp_toggle <= req_sync;
            end

            // The response data has been held through the return synchronizer.
            if (response_arrived) begin
                response_seen <= rsp_sync;
                reply_data <= rsp_data_hold;
                reply_valid <= 1'b1;
                before_first_response <= 1'b0;
            end

            if (accept_command)
                outstanding <= outstanding + COUNT_ONE;
            else if (response_arrived)
                outstanding <= outstanding - COUNT_ONE;
        end
    end

    always @(posedge clk) begin
        if (i_ce && (req_sync != rsp_toggle))
            assert ((held_reply == DATA_ZERO) || (held_reply == connector_word));
    end

    assert property (!before_first_response || (outstanding <= COUNT_ONE));
endmodule
