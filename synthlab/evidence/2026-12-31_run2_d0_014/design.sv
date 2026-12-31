module adc_programmed_scanner #(
    parameter integer LIST_LEN = 8,
    parameter integer DELAY_WIDTH = 3,
    parameter [DELAY_WIDTH-1:0] DEFAULT_SETTLE = 4
) (
    input  wire clk,
    input  wire i_ce,

    input  wire cmd_valid,
    output wire cmd_ready,
    input  wire cmd_start,
    input  wire [((LIST_LEN <= 1) ? 1 : $clog2(LIST_LEN))-1:0] cmd_index,
    input  wire [31:0] cmd_channel,
    input  wire [DELAY_WIDTH-1:0] cmd_delay,

    // Continuously available converter bus, not a request interface.
    input  wire [31:0] adc_data,
    output reg  [31:0] selected_channel,
    output wire busy,

    output wire sample_valid,
    input  wire sample_ready,
    output reg  [31:0] sample_index,
    output reg  [31:0] sample_channel,
    output reg  [31:0] sample_settle,
    output reg  [31:0] sample_data
);
    // Supported configuration: LIST_LEN >= 1 and 1 <= DELAY_WIDTH <= 32.
    localparam [31:0] LAST_INDEX = LIST_LEN - 1;
    localparam [31:0] MAX_SETTLE = {DELAY_WIDTH{1'b1}};

    reg [31:0] channel_list [0:LIST_LEN-1];
    reg [DELAY_WIDTH-1:0] delay_list [0:LIST_LEN-1];
    reg [31:0] list_index;
    reg [31:0] slots_left;
    reg [31:0] settle_left;
    reg [31:0] settle_elapsed;
    reg scope_open;
    reg sample_pending;
    integer init_entry;

    assign busy = scope_open;

    // cmd_start selects a scan; otherwise the command programs one entry.
    // For non-power-of-two LIST_LEN, invalid programming indices are refused.
    // At the default LIST_LEN, every representable cmd_index is valid.
    assign cmd_ready = i_ce && !scope_open &&
                       (cmd_start || (cmd_index < LIST_LEN));

    // Valid never depends on receiver readiness. The global enable qualifies
    // both interfaces so no transfer is reported while all state is frozen.
    assign sample_valid = i_ce && scope_open && sample_pending;

    initial begin
        scope_open = 1'b0;
        sample_pending = 1'b0;
        list_index = 32'd0;
        slots_left = 32'd0;
        settle_left = 32'd0;
        settle_elapsed = 32'd0;
        selected_channel = 32'd0;
        sample_index = 32'd0;
        sample_channel = 32'd0;
        sample_settle = 32'd0;
        sample_data = 32'd0;
        for (init_entry = 0; init_entry < LIST_LEN;
             init_entry = init_entry + 1) begin
            channel_list[init_entry] = init_entry;
            delay_list[init_entry] = DEFAULT_SETTLE;
        end
    end

    // A programmed delay is represented exactly, without clamping or truncating
    // an accepted command. At default parameters every delay is at most seven
    // enabled cycles, avoiding effectively unbounded waits from wide random data.
    // An accepted start produces one sample per list entry, in list order.
    always @(posedge clk) begin
        if (i_ce) begin
            if (!scope_open) begin
                sample_pending <= 1'b0;
                if (cmd_valid && cmd_ready) begin
                    if (cmd_start) begin
                        scope_open <= 1'b1;
                        list_index <= 32'd0;
                        slots_left <= LAST_INDEX;
                        selected_channel <= channel_list[0];
                        settle_left <= delay_list[0];
                        settle_elapsed <= 32'd0;
                    end else begin
                        channel_list[cmd_index] <= cmd_channel;
                        delay_list[cmd_index] <= cmd_delay;
                    end
                end
            end else if (sample_pending) begin
                // Hold the complete output item until this output's own
                // ready is asserted. No new command is needed for progress.
                if (sample_ready) begin
                    sample_pending <= 1'b0;
                    if (slots_left == 32'd0) begin
                        scope_open <= 1'b0;
                    end else begin
                        list_index <= list_index + 32'd1;
                        slots_left <= slots_left - 32'd1;
                        selected_channel <= channel_list[list_index + 32'd1];
                        settle_left <= delay_list[list_index + 32'd1];
                        settle_elapsed <= 32'd0;
                    end
                end
            end else if (settle_left != 32'd0) begin
                settle_left <= settle_left - 32'd1;
                settle_elapsed <= settle_elapsed + 32'd1;
            end else begin
                // Capture into an empty output register regardless of ready.
                sample_pending <= 1'b1;
                sample_index <= list_index;
                sample_channel <= selected_channel;
                sample_settle <= settle_elapsed;
                sample_data <= adc_data;
            end
        end
    end

    always @(*) begin
        if (scope_open && sample_pending)
            assert ((sample_channel == channel_list[sample_index]) &&
                    (sample_settle == delay_list[sample_index]) &&
                    (sample_index == (LAST_INDEX - slots_left)));
    end
endmodule