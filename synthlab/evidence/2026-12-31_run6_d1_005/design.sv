module issue_trace_fifo #(
    parameter integer WORD_W = 64,
    parameter integer DEPTH = 6,
    parameter integer DRAIN_LOG2 = 3
) (
    input wire clk,
    input wire rst_n,
    input wire i_ce,
    input wire i_clear,
    input wire i_valid,
    input wire [WORD_W-1:0] i_data,
    output wire o_ready,
    output wire o_valid,
    output wire [WORD_W-1:0] o_data,
    output reg [WORD_W-1:0] o_retired,
    output reg [$clog2(DEPTH+1)-1:0] o_count,
    output wire [DEPTH*WORD_W-1:0] o_entries
);
    reg [WORD_W-1:0] entries [0:DEPTH-1];
    reg [DRAIN_LOG2-1:0] service_slot;
    wire push = i_valid && o_ready;
    integer n;
    genvar g;

    initial begin
        o_retired = 64'd0;
        o_count = 0;
        service_slot = 0;
        for (n = 0; n < DEPTH; n = n + 1)
            entries[n] = 64'd0;
    end

    assign o_valid = i_ce && (&service_slot) && (o_count != 0);
    assign o_ready = i_ce && ((o_count < DEPTH) || o_valid);
    assign o_data = entries[0];
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : export_entries
            assign o_entries[g*WORD_W +: WORD_W] = entries[g];
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            o_retired <= 64'd0;
            o_count <= 0;
            service_slot <= 0;
            for (n = 0; n < DEPTH; n = n + 1)
                entries[n] <= 64'd0;
        end else if (i_ce) begin
            if (i_clear) begin
                o_retired <= 64'd0;
                o_count <= 0;
                service_slot <= 0;
            end else begin
                service_slot <= service_slot + 1'b1;
                if (o_valid) begin
                    o_retired <= o_retired + 64'd1;
                    for (n = 0; n < DEPTH-1; n = n + 1)
                        entries[n] <= entries[n+1];
                end
                if (push)
                    entries[o_count - o_valid] <= i_data;
                case ({push, o_valid})
                    2'b10: o_count <= o_count + 1'b1;
                    2'b01: o_count <= o_count - 1'b1;
                    default: o_count <= o_count;
                endcase
            end
        end
    end
endmodule

module profile_microsequencer #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] PASSES = 64'd6,
    parameter integer TRACE_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  start_valid,
    output wire                  start_ready,
    output wire                  o_done_valid,
    input  wire                  done_ready,
    output wire                  o_dispatch,
    output wire                  o_kernel,
    output wire [WORD_W-1:0]     o_micro_pc,
    output wire [WORD_W-1:0]     o_return_pc,
    output wire [WORD_W-1:0]     o_issue_count,
    output wire                  o_trace_valid,
    output wire [WORD_W-1:0]     o_trace_data,
    output wire [WORD_W-1:0]     o_trace_retired,
    output wire [$clog2(TRACE_DEPTH+1)-1:0] o_trace_pending
);
    localparam [WORD_W-1:0] A_IDLE     = 64'd0;
    localparam [WORD_W-1:0] A_DISPATCH = 64'd16;
    localparam [WORD_W-1:0] A_CALL     = 64'd17;
    localparam [WORD_W-1:0] A_LOOP     = 64'd18;
    localparam [WORD_W-1:0] A_DONE     = 64'd32;
    localparam [WORD_W-1:0] A_KERNEL   = 64'd64;
    localparam [WORD_W-1:0] A_RETURN   = 64'd65;
    localparam [WORD_W-1:0] ISSUE_LIMIT = PASSES + PASSES;

    reg [WORD_W-1:0] micro_pc;
    reg [WORD_W-1:0] return_pc;
    reg [WORD_W-1:0] dispatch_count;
    reg [WORD_W-1:0] kernel_count;
    reg [WORD_W-1:0] total_count;
    reg window;
    reg done_valid;
    reg pv;
    wire trace_ready;
    wire [$clog2(TRACE_DEPTH+1)-1:0] trace_count;
    wire [WORD_W-1:0] trace_retired;
    wire [TRACE_DEPTH*WORD_W-1:0] trace_entries;
    wire issue_valid;
    wire trace_clear;
    assign issue_valid = ((micro_pc == A_DISPATCH) && (dispatch_count < PASSES))
                      || ((micro_pc == A_KERNEL) && (kernel_count < PASSES));
    assign trace_clear = start_valid && start_ready;
    assign o_trace_retired = trace_retired;
    assign o_trace_pending = trace_count;
    issue_trace_fifo #(.WORD_W(WORD_W), .DEPTH(TRACE_DEPTH)) trace_unit (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce), .i_clear(trace_clear),
        .i_valid(issue_valid), .i_data(total_count + 64'd1),
        .o_ready(trace_ready), .o_valid(o_trace_valid),
        .o_data(o_trace_data), .o_retired(trace_retired),
        .o_count(trace_count), .o_entries(trace_entries)
    );


    initial begin
        micro_pc       = A_IDLE;
        return_pc      = 64'd0;
        dispatch_count = 64'd0;
        kernel_count   = 64'd0;
        total_count    = 64'd0;
        window         = 1'b0;
        done_valid     = 1'b0;
        pv             = 1'b0;
    end

    assign start_ready = rst_n && i_ce && !window && !done_valid
                       && (micro_pc == A_IDLE) && (trace_count == 0);
    assign o_done_valid = done_valid;
    assign o_micro_pc = micro_pc;
    assign o_return_pc = return_pc;
    assign o_issue_count = total_count;
    assign o_dispatch = i_ce && window && (micro_pc == A_DISPATCH)
                      && (dispatch_count < PASSES) && trace_ready;
    assign o_kernel = i_ce && window && (micro_pc == A_KERNEL)
                    && (kernel_count < PASSES) && trace_ready;

    // An accepted start opens the profiling window. Completion closes it.
    // Each iteration issues a dispatch operation and calls a kernel routine.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            micro_pc       <= A_IDLE;
            return_pc      <= 64'd0;
            dispatch_count <= 64'd0;
            kernel_count   <= 64'd0;
            total_count    <= 64'd0;
            window         <= 1'b0;
            done_valid     <= 1'b0;
            pv             <= 1'b0;
        end else if (i_ce) begin
            pv <= 1'b1;

            if (done_valid && done_ready)
                done_valid <= 1'b0;

            case (micro_pc)
                A_IDLE: begin
                    if (start_valid && start_ready) begin
                        dispatch_count <= 64'd0;
                        kernel_count   <= 64'd0;
                        total_count    <= 64'd0;
                        return_pc      <= 64'd0;
                        window         <= 1'b1;
                        micro_pc       <= A_DISPATCH;
                    end
                end

                A_DISPATCH: begin
                    if (dispatch_count < PASSES) begin
                        if (trace_ready) begin
                        dispatch_count <= dispatch_count + 64'd1;
                        total_count    <= total_count + 64'd1;
                        micro_pc       <= micro_pc + 64'd1;
                        end
                    end else begin
                        micro_pc <= A_DONE;
                    end
                end

                A_CALL: begin
                    return_pc <= micro_pc + 64'd1;
                    micro_pc  <= A_KERNEL;
                end

                A_KERNEL: begin
                    if (kernel_count < PASSES) begin
                        if (trace_ready) begin
                        kernel_count <= kernel_count + 64'd1;
                        total_count  <= total_count + 64'd1;
                            micro_pc <= micro_pc + 64'd1;
                    end
                    end else begin
                    micro_pc <= micro_pc + 64'd1;
                    end
                end

                A_RETURN: begin
                    micro_pc <= return_pc;
                end

                A_LOOP: begin
                    if (dispatch_count < PASSES)
                        micro_pc <= A_DISPATCH;
                    else
                        micro_pc <= A_DONE;
                end

                A_DONE: begin
                    window     <= 1'b0;
                    done_valid <= 1'b1;
                    micro_pc   <= A_IDLE;
                end

                default: begin
                    micro_pc <= A_DONE;
                end
            endcase
        end
    end

    // The fixed-rate trace receiver accepts every valid record.
    always @(posedge clk) begin
        if (pv && o_trace_valid)
            assert (o_trace_data == trace_retired + 64'd1);
    end

    // In the preceding cycle's profiling window, at most ISSUE_LIMIT
    // dispatch and kernel operations may have been issued in total.
    always @(posedge clk) begin
        if (pv && $past(window))
            assert ($past(total_count) <= ISSUE_LIMIT);
    end
endmodule
