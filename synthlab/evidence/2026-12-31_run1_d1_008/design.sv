module audio_phase_trim_allocator #(
    parameter integer PHASES = 6,
    parameter [31:0] RECOVERY_CYCLES = 32'd4,
    parameter [31:0] STRETCH_QUANTA = 32'd4
) (
    input wire clk,
    input wire load, step,
    output reg [PHASES*32-1:0] words,
    output reg [$clog2(PHASES)-1:0] phase,
    output reg [31:0] total
);
    reg [31:0] trim [0:PHASES-1];
    integer init_slot, out_slot, load_slot;
    initial begin
        phase = 0;
        for (init_slot = 0; init_slot < PHASES; init_slot = init_slot + 1)
            trim[init_slot] = 32'd0;
    end
    always @(*) begin
        total = 32'd0;
        for (out_slot = 0; out_slot < PHASES; out_slot = out_slot + 1) begin
            words[out_slot*32 +: 32] = trim[out_slot];
            total = total + trim[out_slot];
        end
    end
    always @(posedge clk) begin
        if (load) begin
            for (load_slot = 0; load_slot < PHASES; load_slot = load_slot + 1)
                trim[load_slot] <= ((RECOVERY_CYCLES / PHASES) +
                    ((((load_slot + PHASES - phase) % PHASES) < (RECOVERY_CYCLES % PHASES)) ? 32'd1 : 32'd0)) * STRETCH_QUANTA;
        end else if (step) begin
            trim[phase] <= trim[phase] - STRETCH_QUANTA;
            phase <= (phase == PHASES-1) ? 0 : phase + 1'b1;
        end
    end
endmodule

module audio_period_stretcher #(
    parameter [31:0] BASE_TICKS      = 32'd4,
    parameter [31:0] RECOVERY_CYCLES = 32'd4,
parameter [31:0] STRETCH_QUANTA  = 32'd4,
parameter integer TRIM_PHASES = 6
) (
    input  wire        clk,
    input  wire        droop_valid,
    output wire        droop_ready,
    output wire        period_valid,
    input  wire        period_ready,
output reg  [31:0] period_ticks,
output wire [TRIM_PHASES*32-1:0] phase_trims,
output wire [$clog2(TRIM_PHASES)-1:0] trim_phase
);
    reg        stretch_active;
    reg [31:0] recovery_count;
    reg [31:0] stretch_amount;
    reg        window_open;
    reg        past_valid;
    wire [31:0] trim_total;
    audio_phase_trim_allocator #(.PHASES(TRIM_PHASES),
        .RECOVERY_CYCLES(RECOVERY_CYCLES), .STRETCH_QUANTA(STRETCH_QUANTA)) phase_allocator (
        .clk(clk), .load(droop_valid && droop_ready),
        .step(period_ready && stretch_active), .words(phase_trims),
        .phase(trim_phase), .total(trim_total));

    // Each accepted output programs one audio-clock period in a divider.
    // Normal periods are available continuously; a droop request stretches
    // the following periods, tapering the extension during recovery.
    assign period_valid = 1'b1;
    assign droop_ready = period_ready && !stretch_active &&
                         (RECOVERY_CYCLES != 32'd0);

    initial begin
        stretch_active = 1'b0;
        recovery_count = 32'd0;
        stretch_amount = 32'd0;
        period_ticks   = BASE_TICKS;
        window_open    = 1'b0;
        past_valid     = 1'b0;
    end

    always @(posedge clk) begin
        // Because period_valid is continuously high, period_ready is
        // also the global state enable. Back-pressure freezes every register.
        if (period_ready) begin
            past_valid <= 1'b1;

            if (droop_valid && droop_ready) begin
                stretch_active <= 1'b1;
                recovery_count <= RECOVERY_CYCLES;
                stretch_amount <= RECOVERY_CYCLES * STRETCH_QUANTA;
                period_ticks   <= BASE_TICKS +
                                  RECOVERY_CYCLES * STRETCH_QUANTA;
                // Q: an accepted supply-droop notification opens the scope.
                window_open <= 1'b1;
            end else if (stretch_active) begin
                recovery_count <= recovery_count - 32'd1;
                stretch_amount <= stretch_amount - STRETCH_QUANTA;
period_ticks   <= BASE_TICKS + trim_total - STRETCH_QUANTA;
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
