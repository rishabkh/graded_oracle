module packet_ingress_queue #(
    parameter integer ENTRIES = 8,
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer SPAN_BYTES = 64
) (
    input  wire clk,
    input  wire new_span,
    input  wire enabled,
    input  wire [COUNT_W-1:0] base_addr,
    input  wire in_valid,
    output wire in_ready,
    input  wire [DATA_W-1:0] in_data,
    input  wire in_last,
    output wire out_valid,
    input  wire out_ready,
    output wire [DATA_W-1:0] out_data,
    output wire out_last,
    output wire [COUNT_W-1:0] tail_addr,
    output reg [$clog2(ENTRIES):0] queued,
    output reg [$clog2(SPAN_BYTES+1)-1:0] credit
);
    // ENTRIES is a power of two; pointers wrap at the array boundary.
    localparam integer PTR_W = $clog2(ENTRIES);
    localparam integer CREDIT_W = $clog2(SPAN_BYTES+1);
    localparam [PTR_W:0] FULL_COUNT = (PTR_W+1)'(ENTRIES);
    reg [DATA_W-1:0] data_q [0:ENTRIES-1];
    reg last_q [0:ENTRIES-1];
    reg [PTR_W-1:0] read_ptr;
    reg [PTR_W-1:0] write_ptr;
    reg span_closed;

    assign in_ready = enabled && !span_closed &&
                      (queued < FULL_COUNT) &&
                      (credit != {CREDIT_W{1'b0}});
    assign out_valid = (queued != {(PTR_W+1){1'b0}});
    assign out_data = data_q[read_ptr];
    assign out_last = last_q[read_ptr];
    // The committed prefix followed by these entries forms one span.
    assign tail_addr = base_addr + COUNT_W'(queued);
    wire take = in_valid && in_ready;
    wire send = out_valid && out_ready;

    integer j;
    initial begin
        read_ptr = {PTR_W{1'b0}};
        write_ptr = {PTR_W{1'b0}};
        queued = {(PTR_W+1){1'b0}};
        credit = CREDIT_W'(SPAN_BYTES);
        span_closed = 1'b0;
        for (j = 0; j < ENTRIES; j = j + 1) begin
            data_q[j] = {DATA_W{1'b0}};
            last_q[j] = 1'b0;
        end
    end

    always @(posedge clk) begin
        case ({take, send})
            2'b10: queued <= queued + 1'b1;
            2'b01: queued <= queued - 1'b1;
            default: queued <= queued;
        endcase
        if (take) begin
            data_q[write_ptr] <= in_data;
            last_q[write_ptr] <= in_last;
            write_ptr <= write_ptr + 1'b1;
        end
        if (send) begin
            read_ptr <= read_ptr + 1'b1;
        end
        // Reserving a span replenishes admission credits, not storage.
        // Entries already accepted are never cleared by this operation.
        if (new_span) begin
            credit <= CREDIT_W'(SPAN_BYTES);
            span_closed <= 1'b0;
        end else if (take) begin
            credit <= credit - 1'b1;
            if (in_last) begin
                span_closed <= 1'b1;
            end
        end
    end
endmodule

module packet_buffer_writer #(
    parameter integer INGRESS_DEPTH = 8,
    parameter integer DEPTH = 64,
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8
) (
    input  wire                   clk,

    input  wire                   arm_valid,
    output wire                   arm_ready,
    input  wire                   start_valid,
    output wire                   start_ready,

    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [DATA_W-1:0]      in_data,
    input  wire                   in_last,

    output wire                   out_valid,
    input  wire                   out_ready,
    output wire [DATA_W-1:0]      out_data,
    output wire                   out_last,
    output wire [COUNT_W-1:0]     out_addr,
    output wire [$clog2(INGRESS_DEPTH):0] ingress_queued,
    output wire [$clog2(DEPTH+1)-1:0] ingress_credit,
    output reg [COUNT_W-1:0]      store_addr,
    output reg [$clog2(DEPTH+1)-1:0] stored_count,

    output wire                   done_valid,
    input  wire                   done_ready,
    output wire [COUNT_W-1:0]     done_length,
    output wire [COUNT_W-1:0]     done_end,
    output wire                   done_eop
);
    // Supported DEPTH values are powers of two, at least two,
    // and small enough to be represented by COUNT_W bits.
    localparam integer INDEX_W = $clog2(DEPTH);
    localparam [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = COUNT_W'(DEPTH);
    localparam [COUNT_W-1:0] LAST_COUNT = CAPACITY - ONE;

    localparam [7:0] PH_IDLE  = 8'd0;
    localparam [7:0] PH_ARMED = 8'd1;
    localparam [7:0] PH_WRITE = 8'd2;
    localparam [7:0] PH_DONE  = 8'd3;

    reg [DATA_W-1:0] data_mem [0:DEPTH-1];
    reg              last_mem [0:DEPTH-1];

    // Extended byte addresses wrap naturally; their low bits select
    // the circular buffer entries.
    reg [COUNT_W-1:0] wr_addr;
    reg [COUNT_W-1:0] rd_addr;
    reg [COUNT_W-1:0] used;
    reg [COUNT_W-1:0] arm_base;
    reg [COUNT_W-1:0] byte_count;
    reg [COUNT_W-1:0] emitted_count;
    reg [COUNT_W-1:0] length_capture;
    reg [COUNT_W-1:0] end_capture;
    reg               eop_capture;

    reg [7:0] phase;
    reg       arm_seen;
    reg       start_seen;
    reg       scope_armed;

    // ARM reserves an empty buffer span. START enables stream writes.
    // EOP or exhaustion of the reservation finishes that span.
    // Long packets can span reservations; done_eop distinguishes their
    // final reservation from a full intermediate fragment.
    assign arm_ready = (phase == PH_IDLE) && (used == ZERO);
    assign start_ready = (phase == PH_ARMED);

    // Cut-through draining never waits for EOP or another input beat.
    assign out_valid = (stored_count != ZERO);
    assign out_data = data_mem[rd_addr[INDEX_W-1:0]];
    assign out_last = last_mem[rd_addr[INDEX_W-1:0]];
    assign out_addr = rd_addr;

    assign done_valid = (phase == PH_DONE);
    assign done_length = length_capture;
    assign done_end = end_capture;
    assign done_eop = eop_capture;

    wire arm_fire = arm_valid && arm_ready;
    wire start_fire = start_valid && start_ready;
    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire done_fire = done_valid && done_ready;
    wire staging_valid;
    wire [DATA_W-1:0] staging_data;
    wire staging_last;
    wire [COUNT_W-1:0] staging_tail;
    wire staging_ready = (stored_count < CAPACITY);
    wire store_fire = staging_valid && staging_ready;

    packet_ingress_queue #(
        .ENTRIES(INGRESS_DEPTH),
        .DATA_W(DATA_W),
        .COUNT_W(COUNT_W),
        .SPAN_BYTES(DEPTH)
    ) ingress (
        .clk(clk),
        .new_span(arm_fire),
        .enabled(phase == PH_WRITE),
        .base_addr(store_addr),
        .in_valid(in_valid),
        .in_ready(in_ready),
        .in_data(in_data),
        .in_last(in_last),
        .out_valid(staging_valid),
        .out_ready(staging_ready),
        .out_data(staging_data),
        .out_last(staging_last),
        .tail_addr(staging_tail),
        .queued(ingress_queued),
        .credit(ingress_credit)
    );

    integer k;
    initial begin
        wr_addr = ZERO;
        rd_addr = ZERO;
        used = ZERO;
        store_addr = ZERO;
        stored_count = 0;
        arm_base = ZERO;
        byte_count = ZERO;
        emitted_count = ZERO;
        length_capture = ZERO;
        end_capture = ZERO;
        eop_capture = 1'b0;
        phase = PH_IDLE;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        scope_armed = 1'b0;
        for (k = 0; k < DEPTH; k = k + 1) begin
            data_mem[k] = {DATA_W{1'b0}};
            last_mem[k] = 1'b0;
        end
    end

    // Idle condition: arm_valid, start_valid, in_valid, out_ready,
    // and done_ready are all low. Every register and array then holds.
    always @(posedge clk) begin
        case ({store_fire, pop})
            2'b10: stored_count <= stored_count + 1'b1;
            2'b01: stored_count <= stored_count - 1'b1;
            default: stored_count <= stored_count;
        endcase
        if (store_fire) begin
            data_mem[store_addr[INDEX_W-1:0]] <= staging_data;
            last_mem[store_addr[INDEX_W-1:0]] <= staging_last;
            store_addr <= store_addr + ONE;
        end
        case ({push, pop})
            2'b10: used <= used + ONE;
            2'b01: used <= used - ONE;
            default: used <= used;
        endcase

        if (pop) begin
            rd_addr <= rd_addr + ONE;
            emitted_count <= emitted_count + ONE;
        end

        if (arm_fire) begin
            phase <= PH_ARMED;
            arm_seen <= 1'b1;
            start_seen <= 1'b0;
            arm_base <= rd_addr;
            byte_count <= ZERO;
            emitted_count <= ZERO;
            // Q is the first accepted ARM operation; this never clears.
            scope_armed <= 1'b1;
        end

        if (start_fire) begin
            phase <= PH_WRITE;
            start_seen <= 1'b1;
        end

        if (push) begin
            wr_addr <= wr_addr + ONE;
            byte_count <= byte_count + ONE;
            if (in_last || (byte_count == LAST_COUNT)) begin
                phase <= PH_DONE;
                length_capture <= byte_count + ONE;
                end_capture <= staging_tail + ONE;
                eop_capture <= in_last;
            end
        end

        if (done_fire) begin
            phase <= PH_IDLE;
            arm_seen <= 1'b0;
            start_seen <= 1'b0;
        end
    end

    // After the first ARM, START requires an arm record, and FINISH
    // requires both earlier records and the corresponding buffer span.
    assert property (
        !scope_armed ||
        (((phase != PH_WRITE) || arm_seen) &&
         ((phase != PH_DONE) ||
          (arm_seen && start_seen &&
           (end_capture == (arm_base + length_capture)))))
    );
endmodule
