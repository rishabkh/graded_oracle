module triggered_trace_window #(
    parameter integer DEPTH = 256,
parameter integer DATA_WIDTH = 32,
parameter integer QUEUE_DEPTH = 7
) (
    input  wire clk,
    input  wire rst_n,

    input  wire in_valid,
    output wire in_ready,
    input  wire [DATA_WIDTH-1:0] in_data,
    input  wire in_trigger,

    output reg  out_valid,
    input  wire out_ready,
    output reg  [DATA_WIDTH-1:0] out_data,

    input  wire [((DEPTH > 1) ? $clog2(DEPTH) : 1)-1:0] trace_read_addr,
    output wire [DATA_WIDTH-1:0] trace_read_data,
    output reg  [((DEPTH > 1) ? $clog2(DEPTH) : 1)-1:0] write_ptr,
    output reg  [((DEPTH > 1) ? $clog2(DEPTH) : 1)-1:0] trigger_pos,
    output reg  [$clog2(DEPTH+1)-1:0] post_count,
    output reg  [$clog2(DEPTH+1)-1:0] remaining,
    output reg  armed,
output wire capture_done,
output reg  [$clog2(DEPTH+1)-1:0] out_capture_left,
output reg  out_trigger,
output wire [$clog2(QUEUE_DEPTH):0] queued_samples
);

    localparam integer COUNT_WIDTH = $clog2(DEPTH+1);
    localparam [COUNT_WIDTH:0] CAPTURE_BUDGET = DEPTH;
localparam integer QUEUE_ADDR_WIDTH = $clog2(QUEUE_DEPTH);

    reg [DATA_WIDTH-1:0] trace_mem [0:DEPTH-1];
reg [DATA_WIDTH-1:0] sample_fifo [0:QUEUE_DEPTH-1];
reg [COUNT_WIDTH-1:0] budget_fifo [0:QUEUE_DEPTH-1];
reg trigger_fifo [0:QUEUE_DEPTH-1];
reg [QUEUE_ADDR_WIDTH:0] fifo_write_ptr;
reg [QUEUE_ADDR_WIDTH:0] fifo_read_ptr;

wire [QUEUE_ADDR_WIDTH-1:0] fifo_write_index = fifo_write_ptr[QUEUE_ADDR_WIDTH-1:0];
wire [QUEUE_ADDR_WIDTH-1:0] fifo_read_index = fifo_read_ptr[QUEUE_ADDR_WIDTH-1:0];
wire fifo_empty = fifo_write_ptr == fifo_read_ptr;
wire fifo_full = (fifo_write_index == fifo_read_index) &&
                 (fifo_write_ptr[QUEUE_ADDR_WIDTH] != fifo_read_ptr[QUEUE_ADDR_WIDTH]);
wire output_available = !out_valid || out_ready;
wire fifo_pop = !fifo_empty && output_available;
assign queued_samples =
    (fifo_write_ptr[QUEUE_ADDR_WIDTH] == fifo_read_ptr[QUEUE_ADDR_WIDTH])
    ? ({1'b0, fifo_write_index} - {1'b0, fifo_read_index})
    : (QUEUE_DEPTH + {1'b0, fifo_write_index} - {1'b0, fifo_read_index});

// Capture occurs at admission; forwarding drains independently of capture.
assign in_ready = !fifo_full || fifo_pop;
    wire take_sample = in_valid && in_ready;

    // Capture completion freezes only the trace tap, not the stream.
    wire capture_allowed = !armed || (remaining != 0);
    wire write_trace = take_sample && capture_allowed;
    assign capture_done = armed && (remaining == 0);

    assign trace_read_data = (trace_read_addr < DEPTH)
                           ? trace_mem[trace_read_addr]
                           : {DATA_WIDTH{1'b0}};

initial begin
    fifo_write_ptr = 0;
    fifo_read_ptr = 0;
    for (integer n = 0; n < QUEUE_DEPTH; n = n + 1) begin
        sample_fifo[n] = {DATA_WIDTH{1'b0}};
        budget_fifo[n] = DEPTH;
        trigger_fifo[n] = 1'b0;
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        fifo_write_ptr <= 0;
        fifo_read_ptr <= 0;
        for (integer n = 0; n < QUEUE_DEPTH; n = n + 1) begin
            sample_fifo[n] <= {DATA_WIDTH{1'b0}};
            budget_fifo[n] <= DEPTH;
            trigger_fifo[n] <= 1'b0;
        end
    end else begin
        if (take_sample) begin
            sample_fifo[fifo_write_index] <= in_data;
            budget_fifo[fifo_write_index] <= remaining;
            trigger_fifo[fifo_write_index] <= in_trigger;
            if (fifo_write_index == QUEUE_DEPTH - 1)
                fifo_write_ptr <= {!fifo_write_ptr[QUEUE_ADDR_WIDTH], {QUEUE_ADDR_WIDTH{1'b0}}};
            else
                fifo_write_ptr <= fifo_write_ptr + 1'b1;
        end
        if (fifo_pop) begin
            if (fifo_read_index == QUEUE_DEPTH - 1)
                fifo_read_ptr <= {!fifo_read_ptr[QUEUE_ADDR_WIDTH], {QUEUE_ADDR_WIDTH{1'b0}}};
            else
                fifo_read_ptr <= fifo_read_ptr + 1'b1;
        end
    end
end

    initial begin
        write_ptr = 0;
        trigger_pos = 0;
        post_count = 0;
        remaining = DEPTH;
        armed = 1'b0;
        out_valid = 1'b0;
        out_data = {DATA_WIDTH{1'b0}};
out_capture_left = DEPTH;
out_trigger = 1'b0;
        for (integer n = 0; n < DEPTH; n = n + 1)
            trace_mem[n] = {DATA_WIDTH{1'b0}};
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_ptr <= 0;
            trigger_pos <= 0;
            post_count <= 0;
            remaining <= DEPTH;
            armed <= 1'b0;
            out_valid <= 1'b0;
            out_data <= {DATA_WIDTH{1'b0}};
out_capture_left <= DEPTH;
out_trigger <= 1'b0;
            for (integer n = 0; n < DEPTH; n = n + 1)
                trace_mem[n] <= {DATA_WIDTH{1'b0}};
        end else begin
            // Every accepted sample is forwarded, including samples arriving
            // after capture_done. Valid never waits for receiver ready.
            if (out_valid && out_ready)
                out_valid <= 1'b0;

if (fifo_pop) begin
                out_valid <= 1'b1;
out_data <= sample_fifo[fifo_read_index];
out_capture_left <= budget_fifo[fifo_read_index];
out_trigger <= trigger_fifo[fifo_read_index];
            end

            // Before the trigger, maintain a rolling trace. The first accepted
            // trigger starts a DEPTH-sample window including its own sample.
            if (write_trace) begin
                trace_mem[write_ptr] <= in_data;

                if (write_ptr == DEPTH - 1)
                    write_ptr <= 0;
                else
                    write_ptr <= write_ptr + 1'b1;

                if (!armed) begin
                    if (in_trigger) begin
                        armed <= 1'b1;
                        trigger_pos <= write_ptr;
                        post_count <= 1;
                        remaining <= DEPTH - 1;
                    end
                end else begin
                    post_count <= post_count + 1'b1;
                    remaining <= remaining - 1'b1;
                end
            end
        end
    end

    always @(*) begin
        if (armed)
            assert (post_count <= DEPTH);
    end

always @(*) begin
    if (out_valid)
        assert ((out_capture_left >= remaining) &&
                (out_capture_left <= DEPTH));
end

endmodule
