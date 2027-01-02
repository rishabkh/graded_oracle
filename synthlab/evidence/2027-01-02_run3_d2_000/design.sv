module packet_completion_journal #(
    parameter integer ENTRIES = 7,
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer SPAN_BYTES = 64
) (
    input  wire clk,
    input  wire begin_span,
    input  wire sample_valid,
    input  wire [DATA_W-1:0] sample_data,

    input  wire commit_valid,
    output wire commit_ready,
    input  wire [COUNT_W-1:0] commit_length,
    input  wire [COUNT_W-1:0] commit_end,
    input  wire commit_eop,

    output wire out_valid,
    input  wire out_ready,
    output wire [COUNT_W-1:0] out_length,
    output wire [COUNT_W-1:0] out_end,
    output wire out_eop,
    output wire [DATA_W-1:0] out_xor,
    output wire [DATA_W-1:0] out_min,
    output wire [DATA_W-1:0] out_max,
    output wire [DATA_W-1:0] out_first,
    output wire [DATA_W-1:0] out_last,

    output reg [$clog2(ENTRIES+1)-1:0] queued,
    output reg [COUNT_W-1:0] retired_addr,
    output reg [COUNT_W-1:0] committed_delta,
    output wire [COUNT_W-1:0] span_base
);
    localparam integer Q_W = $clog2(ENTRIES+1);
    localparam integer LEN_W = $clog2(SPAN_BYTES);
    localparam [Q_W-1:0] FULL_COUNT = Q_W'(ENTRIES);
    localparam [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE = COUNT_W'(1);

    // SPAN_BYTES is a power of two; codes represent lengths 1..SPAN_BYTES.
    reg [LEN_W-1:0] length_code_q [0:ENTRIES-1];
    reg [COUNT_W-1:0] end_q [0:ENTRIES-1];
    reg eop_q [0:ENTRIES-1];
    reg [DATA_W-1:0] xor_q [0:ENTRIES-1];
    reg [DATA_W-1:0] min_q [0:ENTRIES-1];
    reg [DATA_W-1:0] max_q [0:ENTRIES-1];
    reg [DATA_W-1:0] first_q [0:ENTRIES-1];
    reg [DATA_W-1:0] last_q [0:ENTRIES-1];

    reg [DATA_W-1:0] sample_xor;
    reg [DATA_W-1:0] sample_min;
    reg [DATA_W-1:0] sample_max;
    reg [DATA_W-1:0] sample_first;
    reg [DATA_W-1:0] sample_last;
    reg sample_seen;

    assign out_valid = (queued != {Q_W{1'b0}});
    assign commit_ready = (queued < FULL_COUNT) || send;
    assign out_length = COUNT_W'(length_code_q[0]) + ONE;
    assign out_end = end_q[0];
    assign out_eop = eop_q[0];
    assign out_xor = xor_q[0];
    assign out_min = min_q[0];
    assign out_max = max_q[0];
    assign out_first = first_q[0];
    assign out_last = last_q[0];

    wire send = out_valid && out_ready;
    wire accept = commit_valid && commit_ready;
    wire [Q_W-1:0] insert_index = queued - Q_W'(send);
    wire [COUNT_W-1:0] admitted_length = accept ? commit_length : ZERO;
    wire [COUNT_W-1:0] retired_length = send ? out_length : ZERO;

    // The displacement is an address quantity, wrapping at COUNT_W bits.
    assign span_base = retired_addr + committed_delta;

    integer i;
    initial begin
        queued = {Q_W{1'b0}};
        retired_addr = ZERO;
        committed_delta = ZERO;
        sample_xor = {DATA_W{1'b0}};
        sample_min = {DATA_W{1'b1}};
        sample_max = {DATA_W{1'b0}};
        sample_first = {DATA_W{1'b0}};
        sample_last = {DATA_W{1'b0}};
        sample_seen = 1'b0;
        for (i = 0; i < ENTRIES; i = i + 1) begin
            length_code_q[i] = {LEN_W{1'b0}};
            end_q[i] = ZERO;
            eop_q[i] = 1'b0;
            xor_q[i] = {DATA_W{1'b0}};
            min_q[i] = {DATA_W{1'b0}};
            max_q[i] = {DATA_W{1'b0}};
            first_q[i] = {DATA_W{1'b0}};
            last_q[i] = {DATA_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        case ({accept, send})
            2'b10: queued <= queued + 1'b1;
            2'b01: queued <= queued - 1'b1;
            default: queued <= queued;
        endcase

        committed_delta <= committed_delta + admitted_length - retired_length;
        if (send) begin
            retired_addr <= retired_addr + retired_length;
        end

        // Only the sampling path restarts at ARM; queued reports remain live.
        if (begin_span) begin
            sample_xor <= {DATA_W{1'b0}};
            sample_min <= {DATA_W{1'b1}};
            sample_max <= {DATA_W{1'b0}};
            sample_first <= {DATA_W{1'b0}};
            sample_last <= {DATA_W{1'b0}};
            sample_seen <= 1'b0;
        end else if (sample_valid) begin
            sample_xor <= sample_xor ^ sample_data;
            sample_last <= sample_data;
            sample_seen <= 1'b1;
            if (!sample_seen) begin
                sample_first <= sample_data;
            end
            if (!sample_seen || (sample_data < sample_min)) begin
                sample_min <= sample_data;
            end
            if (!sample_seen || (sample_data > sample_max)) begin
                sample_max <= sample_data;
            end
        end

        // Compact on retirement, then append after the surviving records.
        for (i = 0; i < ENTRIES; i = i + 1) begin
            if (send) begin
                if (i == ENTRIES-1) begin
                    length_code_q[i] <= {LEN_W{1'b0}};
                    end_q[i] <= ZERO;
                    eop_q[i] <= 1'b0;
                    xor_q[i] <= {DATA_W{1'b0}};
                    min_q[i] <= {DATA_W{1'b0}};
                    max_q[i] <= {DATA_W{1'b0}};
                    first_q[i] <= {DATA_W{1'b0}};
                    last_q[i] <= {DATA_W{1'b0}};
                end else begin
                    length_code_q[i] <= length_code_q[i+1];
                    end_q[i] <= end_q[i+1];
                    eop_q[i] <= eop_q[i+1];
                    xor_q[i] <= xor_q[i+1];
                    min_q[i] <= min_q[i+1];
                    max_q[i] <= max_q[i+1];
                    first_q[i] <= first_q[i+1];
                    last_q[i] <= last_q[i+1];
                end
            end
            if (accept && (insert_index == Q_W'(i))) begin
                length_code_q[i] <= LEN_W'(commit_length - ONE);
                end_q[i] <= commit_end;
                eop_q[i] <= commit_eop;
                xor_q[i] <= sample_xor;
                min_q[i] <= sample_min;
                max_q[i] <= sample_max;
                first_q[i] <= sample_first;
                last_q[i] <= sample_last;
            end
        end
    end
endmodule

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
    parameter integer JOURNAL_ENTRIES = 7,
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
    output wire                   done_eop,
    output wire [DATA_W-1:0]       done_xor,
    output wire [DATA_W-1:0]       done_min,
    output wire [DATA_W-1:0]       done_max,
    output wire [DATA_W-1:0]       done_first,
    output wire [DATA_W-1:0]       done_last,
    output wire [$clog2(JOURNAL_ENTRIES+1)-1:0] completion_queued,
    output wire [COUNT_W-1:0]      completion_retired_addr,
    output wire [COUNT_W-1:0]      completion_delta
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

    wire completion_valid = (phase == PH_DONE);
    wire completion_ready;
    wire [COUNT_W-1:0] completion_span_base;

    wire arm_fire = arm_valid && arm_ready;
    wire start_fire = start_valid && start_ready;
    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire done_fire = completion_valid && completion_ready;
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

    packet_completion_journal #(
        .ENTRIES(JOURNAL_ENTRIES),
        .DATA_W(DATA_W),
        .COUNT_W(COUNT_W),
        .SPAN_BYTES(DEPTH)
    ) completion_journal (
        .clk(clk),
        .begin_span(arm_fire),
        .sample_valid(push),
        .sample_data(in_data),
        .commit_valid(completion_valid),
        .commit_ready(completion_ready),
        .commit_length(length_capture),
        .commit_end(end_capture),
        .commit_eop(eop_capture),
        .out_valid(done_valid),
        .out_ready(done_ready),
        .out_length(done_length),
        .out_end(done_end),
        .out_eop(done_eop),
        .out_xor(done_xor),
        .out_min(done_min),
        .out_max(done_max),
        .out_first(done_first),
        .out_last(done_last),
        .queued(completion_queued),
        .retired_addr(completion_retired_addr),
        .committed_delta(completion_delta),
        .span_base(completion_span_base)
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
                end_capture <= completion_span_base + byte_count + ONE;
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
