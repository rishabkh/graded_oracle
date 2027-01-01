module inference_ticket_micropipeline #(
    parameter integer STAGES = 2,
parameter integer WORD_W = 64,
parameter integer QUEUE_DEPTH = 8
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_data,
    output wire                  result_valid,
    output wire [WORD_W-1:0]     result_data,
    output wire [WORD_W-1:0]     result_sequence,
output wire                  replay_fault,
output wire [$clog2(QUEUE_DEPTH):0] buffered_words,
output wire [WORD_W-1:0]     accepted_sequence
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam integer QUEUE_AW = $clog2(QUEUE_DEPTH);
    localparam integer QUEUE_PW = QUEUE_AW + 1;
    reg [WORD_W-1:0] ingress_data [0:QUEUE_DEPTH-1];
    reg [WORD_W-1:0] ingress_sequence [0:QUEUE_DEPTH-1];
    reg [QUEUE_PW-1:0] write_ptr;
    reg [QUEUE_PW-1:0] read_ptr;
    reg [WORD_W-1:0] accepted_count;
    reg dispatch_valid;
    reg [WORD_W-1:0] dispatch_data;
    reg [WORD_W-1:0] dispatch_sequence;
    wire [QUEUE_PW-1:0] queue_used;
    wire queue_empty;
    wire queue_full;
    wire queue_push;
    wire queue_pop;
    wire dispatch_take;
    wire dispatch_ready;
    wire [QUEUE_AW-1:0] write_addr;
    wire [QUEUE_AW-1:0] read_addr;
    integer q;

    function automatic [QUEUE_PW-1:0] advance_queue;
        input [QUEUE_PW-1:0] ptr;
        begin
            advance_queue = ptr;
            if (ptr[QUEUE_AW-1:0] == QUEUE_DEPTH-1) begin
                advance_queue[QUEUE_AW-1:0] = {QUEUE_AW{1'b0}};
                advance_queue[QUEUE_AW] = !ptr[QUEUE_AW];
            end else begin
                advance_queue[QUEUE_AW-1:0] = ptr[QUEUE_AW-1:0] + 1'b1;
            end
        end
    endfunction

    // Event-step model of a bundled-data, two-phase micropipeline.
    // clk schedules an event round, rather than replacing the local
    // request/acknowledge protocol. Each stage has a Muller C-element
    // and a bundled-data latch captured on its request-phase transition.
    // The default specialization contains exactly two storage stages.
    reg  [STAGES-1:0] request_phase;
    reg               sink_ack;
    wire [STAGES-1:0] occupied;
    wire [STAGES-1:0] next_phase;
    wire [STAGES-1:0] capture;

    reg [WORD_W-1:0] payload_store  [0:STAGES-1];
    reg [WORD_W-1:0] sequence_store [0:STAGES-1];
    reg [WORD_W-1:0] capture_count  [0:STAGES-1];
    reg [WORD_W-1:0] retired_count;
    reg armed;
    reg pv;

    // Muller C-element: agreement changes the phase; disagreement holds it.
    function automatic muller;
        input old_phase;
        input request_input;
        input acknowledge_input;
        begin
            case ({request_input, acknowledge_input})
                2'b00: muller = 1'b0;
                2'b11: muller = 1'b1;
                default: muller = old_phase;
            endcase
        end
    endfunction

    assign write_addr = write_ptr[QUEUE_AW-1:0];
    assign read_addr = read_ptr[QUEUE_AW-1:0];
    assign queue_used = (write_ptr[QUEUE_AW] == read_ptr[QUEUE_AW]) ?
                        ({1'b0, write_addr} - {1'b0, read_addr}) :
                        (QUEUE_DEPTH + {1'b0, write_addr} -
                         {1'b0, read_addr});
    assign queue_empty = (write_ptr == read_ptr);
    assign queue_full = (write_addr == read_addr) &&
                        (write_ptr[QUEUE_AW] != read_ptr[QUEUE_AW]);
    assign in_ready = i_ce && !queue_full;
    assign queue_push = in_valid && in_ready;
    assign dispatch_take = i_ce && dispatch_valid && !occupied[0];
    assign dispatch_ready = !dispatch_valid || dispatch_take;
    assign queue_pop = i_ce && !queue_empty && dispatch_ready;
    assign buffered_words = queue_used +
                            {{(QUEUE_PW-1){1'b0}}, dispatch_valid};
    assign accepted_sequence = accepted_count;

    initial begin
        write_ptr = {QUEUE_PW{1'b0}};
        read_ptr = {QUEUE_PW{1'b0}};
        accepted_count = ZERO;
        dispatch_valid = 1'b0;
        dispatch_data = ZERO;
        dispatch_sequence = ZERO;
        for (q = 0; q < QUEUE_DEPTH; q = q + 1) begin
            ingress_data[q] = ZERO;
            ingress_sequence[q] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (queue_push) begin
                ingress_data[write_addr] <= in_data;
                ingress_sequence[write_addr] <= accepted_count;
                write_ptr <= advance_queue(write_ptr);
                accepted_count <= accepted_count + ONE;
            end
            if (queue_pop) begin
                read_ptr <= advance_queue(read_ptr);
                dispatch_data <= ingress_data[read_addr];
                dispatch_sequence <= ingress_sequence[read_addr];
            end
            if (queue_pop)
                dispatch_valid <= 1'b1;
            else if (dispatch_take)
                dispatch_valid <= 1'b0;
        end
    end

    // The result interface is an unbackpressured delivery stream:
    // every asserted result_valid delivers one item on that clock edge.
    // Disabling event processing suppresses delivery and freezes all state.
    assign result_valid = i_ce && occupied[STAGES-1];
    assign result_data = payload_store[STAGES-1];
    assign result_sequence = sequence_store[STAGES-1];
    assign replay_fault = (result_sequence != retired_count);

    genvar g;
    generate
        for (g = 0; g < STAGES; g = g + 1) begin : latch_stage
            wire upstream_request;
            wire downstream_ack;
            wire [WORD_W-1:0] latch_data;
            wire [WORD_W-1:0] latch_sequence;

            if (g == 0) begin : ingress
                // The valid/ready adapter offers a new request phase only
                // when this stage can capture the offered inference word.
                assign upstream_request = request_phase[g] ^ dispatch_take;
                assign latch_data = dispatch_data;
                assign latch_sequence = dispatch_sequence;
            end else begin : internal_link
                assign upstream_request = request_phase[g-1];
                assign latch_data = payload_store[g-1];
                assign latch_sequence = sequence_store[g-1];
            end

            if (g == STAGES-1) begin : terminal_link
                assign downstream_ack = sink_ack;
            end else begin : intermediate_link
                assign downstream_ack = request_phase[g+1];
            end

            assign occupied[g] = request_phase[g] ^ downstream_ack;
            assign next_phase[g] = muller(request_phase[g],
                                          upstream_request,
                                          !downstream_ack);
            assign capture[g] = i_ce &&
                                (next_phase[g] != request_phase[g]);

            initial begin
                request_phase[g] = 1'b0;
                payload_store[g] = ZERO;
                sequence_store[g] = ZERO;
                capture_count[g] = ZERO;
            end

            always @(posedge clk) begin
                if (i_ce) begin
                    request_phase[g] <= next_phase[g];
                    if (capture[g]) begin
                        payload_store[g] <= latch_data;
                        sequence_store[g] <= latch_sequence;
                        capture_count[g] <= capture_count[g] + ONE;
                    end
                end
            end
        end
    endgenerate

    initial begin
        sink_ack = 1'b0;
        retired_count = ZERO;
        armed = 1'b0;
        pv = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            if (capture[0])
                armed <= 1'b1;
            if (occupied[STAGES-1]) begin
                sink_ack <= !sink_ack;
                retired_count <= retired_count + ONE;
            end
        end
    end

    // After the first accepted transaction, a rising result-valid event
    // must never coincide with a replay/out-of-order indication.
    always @(posedge clk) begin
        if (pv && armed && $rose(result_valid))
            assert (!(result_valid && replay_fault));
    end

    always @(posedge clk) begin
        if (pv && dispatch_take)
            assert (dispatch_sequence == capture_count[0]);
    end
endmodule
