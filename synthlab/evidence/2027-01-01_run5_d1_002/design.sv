module sector_request_reservations #(
    parameter integer INDEX_BITS = 3,
    parameter [15:0] SERVICE_SLOTS = 16'd10,
    parameter integer ENTRIES = 6,
    parameter integer COUNT_BITS = $clog2(ENTRIES + 1)
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  i_valid,
    output wire                  i_ready,
    input  wire [1:0]            i_op,
    input  wire [15:0]           i_tag,
    input  wire [INDEX_BITS-1:0] i_index,
    input  wire [15:0]           i_data,
    output wire                  o_valid,
    input  wire                  o_ready,
    output wire [1:0]            o_op,
    output wire [15:0]           o_tag,
    output wire [INDEX_BITS-1:0] o_index,
    output wire [15:0]           o_data,
    output wire [15:0]           o_ticket,
    output reg  [COUNT_BITS-1:0] o_count,
    output reg  [15:0]           o_allocated,
    output wire [ENTRIES*16-1:0] o_tickets
);
    reg [1:0] op_mem [0:ENTRIES-1];
    reg [15:0] tag_mem [0:ENTRIES-1];
    reg [INDEX_BITS-1:0] index_mem [0:ENTRIES-1];
    reg [15:0] data_mem [0:ENTRIES-1];
    reg [15:0] ticket_mem [0:ENTRIES-1];
    wire push;
    wire pop;
    wire [COUNT_BITS-1:0] insert_at = o_count - pop;

    // A shallow shift queue keeps the oldest reservation at entry zero.
    // A departing head also makes room for a new tail when full.
    assign o_valid = (o_count != 0);
    assign pop = i_ce && o_valid && o_ready;
    assign i_ready = i_ce && ((o_count < ENTRIES) || pop);
    assign push = i_valid && i_ready;
    assign o_op = op_mem[0];
    assign o_tag = tag_mem[0];
    assign o_index = index_mem[0];
    assign o_data = data_mem[0];
    assign o_ticket = ticket_mem[0];

    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : reservation_snapshot
            assign o_tickets[g*16 +: 16] = ticket_mem[g];
        end
    endgenerate

    initial begin
        o_count = 0;
        o_allocated = 16'd0;
        for (integer j = 0; j < ENTRIES; j = j + 1) begin
            op_mem[j] = 2'b00;
            tag_mem[j] = 16'd0;
            index_mem[j] = {INDEX_BITS{1'b0}};
            data_mem[j] = 16'd0;
            ticket_mem[j] = 16'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            o_count <= 0;
            o_allocated <= 16'd0;
            for (integer j = 0; j < ENTRIES; j = j + 1) begin
                op_mem[j] <= 2'b00;
                tag_mem[j] <= 16'd0;
                index_mem[j] <= {INDEX_BITS{1'b0}};
                data_mem[j] <= 16'd0;
                ticket_mem[j] <= 16'd0;
            end
        end else if (i_ce) begin
            if (push && !pop)
                o_count <= o_count + 1'b1;
            else if (!push && pop)
                o_count <= o_count - 1'b1;

            if (pop) begin
                for (integer j = 0; j < ENTRIES-1; j = j + 1) begin
                    op_mem[j] <= op_mem[j+1];
                    tag_mem[j] <= tag_mem[j+1];
                    index_mem[j] <= index_mem[j+1];
                    data_mem[j] <= data_mem[j+1];
                    ticket_mem[j] <= ticket_mem[j+1];
                end
            end
            // Tail insertion follows compaction on a simultaneous transfer.
            // Every request reserves a survey and its completion margin.
            if (push) begin
                op_mem[insert_at] <= i_op;
                tag_mem[insert_at] <= i_tag;
                index_mem[insert_at] <= i_index;
                data_mem[insert_at] <= i_data;
                ticket_mem[insert_at] <= o_allocated + SERVICE_SLOTS;
                o_allocated <= o_allocated + SERVICE_SLOTS;
            end
        end
    end
endmodule

module sector_cache_service #(
    parameter [15:0] SUBBLOCKS = 16'd8,
    parameter integer INDEX_BITS = (SUBBLOCKS <= 16'd1) ? 1 : $clog2(SUBBLOCKS),
    parameter integer REQUEST_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [1:0]            in_op,
    input  wire [15:0]           in_tag,
    input  wire [INDEX_BITS-1:0] in_index,
    input  wire [15:0]           in_data,
    output reg                   out_valid,
    input  wire                  out_ready,
    output reg  [1:0]            out_status,
    output reg  [15:0]           out_data,
    output reg                   out_was_dirty,
    output reg  [15:0]           out_ticket,
    output wire [$clog2(REQUEST_DEPTH+1)-1:0] queued_requests,
    output wire [15:0]           reserved_ticket
);

    // One sector, with one shared tag and independently maintained words.
    // Supported SUBBLOCKS values are 1 through 16.
    // Operations: 00 lookup, 01 refill, 10 store, 11 drain-and-clean.
    // Status: 00 success, 01 miss, 10 dirty replacement conflict.
    // A refill supplies one word. A drain returns one word before cleaning it.
    // Dirty data is never discarded by a refill, including on a tag change.
    reg [15:0] sector_tag;
    reg [15:0] words [0:SUBBLOCKS-1];
    reg [SUBBLOCKS-1:0] valid_bits;
    reg [SUBBLOCKS-1:0] dirty_bits;

    reg [1:0] saved_op;
    reg [15:0] saved_tag;
    reg [15:0] saved_data;
    reg [INDEX_BITS-1:0] saved_index;
    reg pending;
    reg dirty_seen;
    reg scope_active;

    // Rolling service-slot coordinates wrap naturally at 16 bits.
    // scan_end terminates the serialized sector survey. deadline reserves
    // two additional slots for completion and timing margin. Its value is
    // returned as a completion ticket and becomes the next allocation base.
    reg [15:0] scan_cursor;
    reg [15:0] scan_end;
    reg [15:0] deadline;
    reg [15:0] budget;

    localparam integer REQUEST_COUNT_BITS = $clog2(REQUEST_DEPTH + 1);
    wire reservation_input_ready;
    wire reservation_valid;
    wire reservation_ready = !pending && !out_valid;
    wire [1:0] reservation_op;
    wire [15:0] reservation_tag, reservation_data, reservation_ticket;
    wire [INDEX_BITS-1:0] reservation_index;
    wire [REQUEST_DEPTH*16-1:0] reservation_tickets;

    // Reserve service coordinates at ingress, independently of response
    // backpressure. The engine consumes these reservations in order.
    sector_request_reservations #(
        .INDEX_BITS(INDEX_BITS),
        .SERVICE_SLOTS(SUBBLOCKS + 16'd2),
        .ENTRIES(REQUEST_DEPTH),
        .COUNT_BITS(REQUEST_COUNT_BITS)
    ) request_reservations (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce),
        .i_valid(in_valid && (in_index < SUBBLOCKS)),
        .i_ready(reservation_input_ready),
        .i_op(in_op), .i_tag(in_tag),
        .i_index(in_index), .i_data(in_data),
        .o_valid(reservation_valid), .o_ready(reservation_ready),
        .o_op(reservation_op), .o_tag(reservation_tag),
        .o_index(reservation_index), .o_data(reservation_data),
        .o_ticket(reservation_ticket),
        .o_count(queued_requests), .o_allocated(reserved_ticket),
        .o_tickets(reservation_tickets)
    );

    wire [15:0] scan_distance = scan_end - scan_cursor;
    wire [15:0] scan_offset = scan_distance - 16'd1;
    wire [INDEX_BITS-1:0] scan_index = scan_offset[INDEX_BITS-1:0];
    wire saved_hit = (saved_tag == sector_tag) && valid_bits[saved_index];
    wire [SUBBLOCKS-1:0] selected_mask =
        {{(SUBBLOCKS-1){1'b0}}, 1'b1} << saved_index;

    // This is a clock-enabled interface: both handshakes are sampled only
    // on i_ce edges. Disabling i_ce freezes every register, including a
    // backpressured response. Valid and response payload remain asserted.
    assign in_ready = reservation_input_ready &&
                      (in_index < SUBBLOCKS);

    initial begin
        sector_tag = 16'd0;
        valid_bits = {SUBBLOCKS{1'b0}};
        dirty_bits = {SUBBLOCKS{1'b0}};
        saved_op = 2'b00;
        saved_tag = 16'd0;
        saved_data = 16'd0;
        saved_index = {INDEX_BITS{1'b0}};
        pending = 1'b0;
        dirty_seen = 1'b0;
        scope_active = 1'b0;
        scan_cursor = 16'd0;
        scan_end = 16'd0;
        deadline = 16'd0;
        budget = 16'd0;
        out_valid = 1'b0;
        out_status = 2'b01;
        out_data = 16'd0;
        out_was_dirty = 1'b0;
        out_ticket = 16'd0;
        for (integer j = 0; j < SUBBLOCKS; j = j + 1)
            words[j] = 16'd0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sector_tag <= 16'd0;
            valid_bits <= {SUBBLOCKS{1'b0}};
            dirty_bits <= {SUBBLOCKS{1'b0}};
            saved_op <= 2'b00;
            saved_tag <= 16'd0;
            saved_data <= 16'd0;
            saved_index <= {INDEX_BITS{1'b0}};
            pending <= 1'b0;
            dirty_seen <= 1'b0;
            scope_active <= 1'b0;
            scan_cursor <= 16'd0;
            scan_end <= 16'd0;
            deadline <= 16'd0;
            budget <= 16'd0;
            out_valid <= 1'b0;
            out_status <= 2'b01;
            out_data <= 16'd0;
            out_was_dirty <= 1'b0;
            out_ticket <= 16'd0;
            for (integer j = 0; j < SUBBLOCKS; j = j + 1)
                words[j] <= 16'd0;
        end else if (i_ce) begin
            if (out_valid && out_ready)
                out_valid <= 1'b0;

            // Q: the first accepted refill. Sticky until reset.
            if (in_valid && in_ready && (in_op == 2'b01))
                scope_active <= 1'b1;

            if (reservation_valid && reservation_ready) begin
                saved_op <= reservation_op;
                saved_tag <= reservation_tag;
                saved_data <= reservation_data;
                saved_index <= reservation_index;
                pending <= 1'b1;
                dirty_seen <= 1'b0;
                scan_end <= reservation_ticket - 16'd2;
                deadline <= reservation_ticket;
                budget <= reservation_ticket - scan_cursor;

            end else if (pending) begin
                if (scan_cursor != scan_end) begin
                    // Survey each sub-block independently. No later input
                    // or receiver readiness is needed to advance this work.
                    dirty_seen <= dirty_seen | dirty_bits[scan_index];
                    scan_cursor <= scan_cursor + 16'd1;
                    budget <= budget - 16'd1;
                end else begin
                    // Completion means producing a response, not its later
                    // consumption. The response buffer supplies backpressure.
                    pending <= 1'b0;
                    budget <= 16'd0;
                    scan_cursor <= deadline;
                    out_valid <= 1'b1;
                    out_status <= 2'b01;
                    out_data <= 16'd0;
                    out_was_dirty <= 1'b0;
                    out_ticket <= deadline;

                    case (saved_op)
                        2'b00: begin
                            if (saved_hit) begin
                                out_status <= 2'b00;
                                out_data <= words[saved_index];
                                out_was_dirty <= dirty_bits[saved_index];
                            end
                        end
                        2'b01: begin
                            if (saved_tag != sector_tag) begin
                                if (dirty_seen) begin
                                    out_status <= 2'b10;
                                end else begin
                                    sector_tag <= saved_tag;
                                    valid_bits <= selected_mask;
                                    dirty_bits <= {SUBBLOCKS{1'b0}};
                                    words[saved_index] <= saved_data;
                                    out_status <= 2'b00;
                                    out_data <= saved_data;
                                end
                            end else if (dirty_bits[saved_index]) begin
                                out_status <= 2'b10;
                            end else begin
                                words[saved_index] <= saved_data;
                                valid_bits[saved_index] <= 1'b1;
                                dirty_bits[saved_index] <= 1'b0;
                                out_status <= 2'b00;
                                out_data <= saved_data;
                            end
                        end
                        2'b10: begin
                            if (saved_hit) begin
                                words[saved_index] <= saved_data;
                                dirty_bits[saved_index] <= 1'b1;
                                out_status <= 2'b00;
                                out_data <= saved_data;
                                out_was_dirty <= 1'b1;
                            end
                        end
                        2'b11: begin
                            if (saved_hit) begin
                                out_status <= 2'b00;
                                out_data <= words[saved_index];
                                out_was_dirty <= dirty_bits[saved_index];
                                dirty_bits[saved_index] <= 1'b0;
                            end
                        end
                    endcase
                end
            end
        end
    end

    // After Q, an accepted request must produce its response before its
    // SUBBLOCKS+2 enabled-cycle budget expires. Output backpressure cannot
    // delay response production, and stalls pause the service clock.
    assert property (!scope_active || !(pending && (budget == 16'd0)));

endmodule
