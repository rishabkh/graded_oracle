module staged_clock_burst #(
    parameter integer DATA_W = 64,
    parameter integer DEPTH = 64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  scope_open,
    input  wire                  scope_close,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_pulses,
    output wire                  burst_clk,
    output reg                   burst_active,
    output reg                   done,
    output wire [DATA_W-1:0]     result_pulses
);
    localparam [DATA_W-1:0] ZERO = {DATA_W{1'b0}};
    localparam [DATA_W-1:0] ONE = {{(DATA_W-1){1'b0}}, 1'b1};
    localparam [DATA_W-1:0] LAST_SLOT = DEPTH - 1;
    localparam [DATA_W:0] TICK_ZERO = {(DATA_W+1){1'b0}};
    localparam [DATA_W:0] TICK_ONE = {{DATA_W{1'b0}}, 1'b1};

    // A serialized burst engine backed by rotating command slots.
    // Only one slot is occupied; input ready supplies back-pressure.
    reg [DATA_W-1:0] slot_data [0:DEPTH-1];
    reg [DEPTH-1:0] slot_valid;
    reg [DATA_W-1:0] slot_index;
    reg [DATA_W-1:0] occupied;
    reg [DATA_W-1:0] requested_count;
    reg [DATA_W-1:0] remaining;
    reg [DATA_W-1:0] retired_count;
    reg [DATA_W:0] countdown;
    reg launch_pending;
    reg pulse_level;
    reg scope_window;
    integer init_index;

    assign in_ready = i_ce && (occupied == ZERO);
    assign burst_clk = pulse_level;
    assign result_pulses = retired_count;

    initial begin
        slot_index = ZERO;
        occupied = ZERO;
        requested_count = ZERO;
        remaining = ZERO;
        retired_count = ZERO;
        countdown = TICK_ZERO;
        launch_pending = 1'b0;
        pulse_level = 1'b0;
        burst_active = 1'b0;
        done = 1'b0;
        scope_window = 1'b0;
        slot_valid = {DEPTH{1'b0}};
        for (init_index = 0; init_index < DEPTH; init_index = init_index + 1)
            slot_data[init_index] = ZERO;
    end

    // All state, including the scope latch and array, freezes when i_ce=0.
    // Bounds are measured in enabled cycles: one launch cycle plus 2*N
    // cycles for N complete low/high/low pulses. The extra countdown bit
    // accommodates 2*N+1 for every DATA_W-bit request.
    always @(posedge clk) begin
        if (i_ce) begin
            if (scope_close)
                scope_window <= 1'b0;
            else if (scope_open)
                scope_window <= 1'b1;

            if (in_valid && in_ready) begin
                slot_data[slot_index] <= in_pulses;
                slot_valid[slot_index] <= 1'b1;
                occupied <= occupied + ONE;
                requested_count <= in_pulses;
                remaining <= ZERO;
                retired_count <= ZERO;
                countdown <= {in_pulses, 1'b0} + TICK_ONE;
                launch_pending <= 1'b1;
                burst_active <= 1'b0;
                pulse_level <= 1'b0;
                done <= 1'b0;
            end else if (launch_pending) begin
                // Read the accepted command from its occupied array slot.
                launch_pending <= 1'b0;
                remaining <= slot_data[slot_index];
                countdown <= countdown - TICK_ONE;
                if (slot_data[slot_index] != ZERO) begin
                    burst_active <= 1'b1;
                end else begin
                    // A zero-pulse request completes without an output edge.
                    burst_active <= 1'b0;
                    occupied <= occupied - ONE;
                    slot_valid[slot_index] <= 1'b0;
                    done <= 1'b1;
                    if (slot_index == LAST_SLOT)
                        slot_index <= ZERO;
                    else
                        slot_index <= slot_index + ONE;
                end
            end else if (burst_active) begin
                // Progress does not depend on another input request.
                countdown <= countdown - TICK_ONE;
                if (!pulse_level) begin
                    pulse_level <= 1'b1;
                end else begin
                    pulse_level <= 1'b0;
                    remaining <= remaining - ONE;
                    retired_count <= retired_count + ONE;
                    if (remaining == ONE) begin
                        burst_active <= 1'b0;
                        occupied <= occupied - ONE;
                        slot_valid[slot_index] <= 1'b0;
                        done <= 1'b1;
                        if (slot_index == LAST_SLOT)
                            slot_index <= ZERO;
                        else
                            slot_index <= slot_index + ONE;
                    end
                end
            end
        end
    end

    // After scope_open until scope_close, an outstanding accepted command
    // must never exhaust its completion countdown.
    always @(*) begin
        if (scope_window && (occupied != ZERO))
            assert (countdown != TICK_ZERO);
    end
endmodule
