module audio_recovery_jobs #(parameter DEPTH = 7, parameter COUNT_W = $clog2(DEPTH+1)) (
    input wire clk, input wire valid, output wire ready,
    input wire [31:0] span, input wire step,
    output wire retire,
    output reg [COUNT_W-1:0] used,
    output wire [DEPTH*32-1:0] spans
);
    reg [31:0] remaining [0:DEPTH-1];
    wire push = valid && ready;
    integer i;
    assign retire = step && (used != 0) && (remaining[0] == 32'd0);
    assign ready = (used < DEPTH) || retire;
    genvar g;
    generate for (g=0; g<DEPTH; g=g+1) begin: expose
        assign spans[32*g +: 32] = remaining[g];
    end endgenerate
    initial begin
        used = 0;
        for (i=0; i<DEPTH; i=i+1) remaining[i] = 32'd0;
    end
    // Retain each descriptor until its terminal normal period is consumed.
    always @(posedge clk) begin
        if (retire)
            for (i=0; i<DEPTH-1; i=i+1) remaining[i] <= remaining[i+1];
        else if (step && (used != 0))
            remaining[0] <= remaining[0] - 32'd1;
        if (push) remaining[used - retire] <= span;
        case ({push, retire})
            2'b10: used <= used + 1'b1;
            2'b01: used <= used - 1'b1;
        endcase
    end
endmodule
module audio_period_stretcher #(
    parameter [31:0] BASE_TICKS      = 32'd4,
    parameter [31:0] RECOVERY_CYCLES = 32'd4,
    parameter [31:0] STRETCH_QUANTA  = 32'd4,
    parameter DROOP_DEPTH = 7
) (
    input  wire        clk,
    input  wire        droop_valid,
    output wire        droop_ready,
    output wire        period_valid,
    input  wire        period_ready,
    output reg  [31:0] period_ticks,
    output wire [$clog2(DROOP_DEPTH+1)-1:0] pending_droops,
    output wire [DROOP_DEPTH*32-1:0] recovery_jobs
);
    reg        stretch_active;
    reg [31:0] recovery_count;
    reg [31:0] stretch_amount;
    reg        window_open;
    reg        past_valid;
    wire job_ready, job_done;
    audio_recovery_jobs #(.DEPTH(DROOP_DEPTH)) job_queue (
        .clk(clk), .valid(droop_valid && (RECOVERY_CYCLES != 32'd0)),
        .ready(job_ready), .span(stretch_active ? recovery_count : RECOVERY_CYCLES),
        .step(period_ready && (pending_droops != 0)), .retire(job_done),
        .used(pending_droops), .spans(recovery_jobs)
    );

    // Each accepted output programs one audio-clock period in a divider.
    // Normal periods are available continuously; a droop request stretches
    // the following periods, tapering the extension during recovery.
    assign period_valid = 1'b1;
    assign droop_ready = job_ready && (RECOVERY_CYCLES != 32'd0);

    initial begin
        stretch_active = 1'b0;
        recovery_count = 32'd0;
        stretch_amount = 32'd0;
        period_ticks   = BASE_TICKS;
        window_open    = 1'b0;
        past_valid     = 1'b0;
    end

    always @(posedge clk) begin
        // Accepted periods advance recovery; incoming droops independently
        // use the recovery-job unit's ready/valid handshake.
        if (period_ready) begin
            past_valid <= 1'b1;

            if (!stretch_active && (pending_droops != 0)) begin
                stretch_active <= 1'b1;
                recovery_count <= recovery_jobs[31:0];
                stretch_amount <= recovery_jobs[31:0] * STRETCH_QUANTA;
                period_ticks   <= BASE_TICKS +
                                  recovery_jobs[31:0] * STRETCH_QUANTA;
                // Starting a queued recovery job opens the scope.
                window_open <= 1'b1;
            end else if (stretch_active) begin
                recovery_count <= recovery_count - 32'd1;
                stretch_amount <= stretch_amount - STRETCH_QUANTA;
                period_ticks   <= BASE_TICKS + recovery_jobs[31:0] * STRETCH_QUANTA;
                if (recovery_count == 32'd1)
                    stretch_active <= 1'b0;
                // Keep the scope open through the recovery-completion edge.
            end else begin
                // Scope-closing event: consume a normal period after recovery.
                window_open <= 1'b0;
            end
        end
    end

    always @(posedge clk) begin
        if (past_valid && window_open && $fell(stretch_active))
            assert ((period_ticks == BASE_TICKS) &&
                    (recovery_count == 32'd0));
    end
endmodule
