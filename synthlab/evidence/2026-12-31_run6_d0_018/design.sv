module feature_sample_hold #(
    parameter integer CHANNELS = 16,
    parameter integer WORD_W = 16,
    parameter integer SEL_W = (CHANNELS > 1) ? $clog2(CHANNELS) : 1
) (
    input  wire                         clk,
    input  wire                         i_ce,
    input  wire                         i_sample,
    input  wire [SEL_W-1:0]             i_sel,
    input  wire [CHANNELS*WORD_W-1:0]   i_features,
    input  wire [CHANNELS*WORD_W-1:0]   i_zero_points,
    output wire                         sample_ready,

    input  wire                         scope_open,
    input  wire                         scope_close,

    output reg                          held_valid,
    output reg  [SEL_W-1:0]             held_sel,
    output reg  [WORD_W-1:0]            held_raw,
    output reg  [WORD_W-1:0]            held_zero,
    output reg  [WORD_W-1:0]            held_value,

    output reg                          readback_valid,
    output reg  [WORD_W-1:0]            readback_data,

    input  wire [SEL_W-1:0]             debug_sel,
    output wire                         debug_valid,
    output wire [WORD_W-1:0]            debug_feature,
    output wire [WORD_W-1:0]            debug_zero_point
);

    reg [WORD_W-1:0] snapshot_data [0:CHANNELS-1];
    reg [WORD_W-1:0] snapshot_zero [0:CHANNELS-1];
    reg [CHANNELS-1:0] snapshot_valid;
    reg window;
    reg pv;

    wire take_sample;
    wire [WORD_W-1:0] selected_feature;
    wire [WORD_W-1:0] selected_zero;

    assign sample_ready = i_ce && (i_sel < CHANNELS);
    assign take_sample = i_sample && sample_ready;
    assign selected_feature = i_features[i_sel*WORD_W +: WORD_W];
    assign selected_zero = i_zero_points[i_sel*WORD_W +: WORD_W];

    // The captured frame is also a readable diagnostic table.
    assign debug_valid = (debug_sel < CHANNELS) && snapshot_valid[debug_sel];
    assign debug_feature = debug_valid ? snapshot_data[debug_sel]
                                       : {WORD_W{1'b0}};
    assign debug_zero_point = debug_valid ? snapshot_zero[debug_sel]
                                          : {WORD_W{1'b0}};

    initial begin
        held_valid = 1'b0;
        held_sel = {SEL_W{1'b0}};
        held_raw = {WORD_W{1'b0}};
        held_zero = {WORD_W{1'b0}};
        held_value = {WORD_W{1'b0}};
        readback_valid = 1'b0;
        readback_data = {WORD_W{1'b0}};
        snapshot_valid = {CHANNELS{1'b0}};
        window = 1'b0;
        pv = 1'b0;
    end

    genvar lane;
    generate
        for (lane = 0; lane < CHANNELS; lane = lane + 1) begin : frame_lanes
            initial begin
                snapshot_data[lane] = {WORD_W{1'b0}};
                snapshot_zero[lane] = {WORD_W{1'b0}};
            end

            always @(posedge clk) begin
                if (take_sample) begin
                    snapshot_data[lane] <= i_features[lane*WORD_W +: WORD_W];
                    snapshot_zero[lane] <= i_zero_points[lane*WORD_W +: WORD_W];
                end
            end
        end
    endgenerate

    // This is a latest-sample interface, not a queued output stream.
    // An accepted strobe immediately publishes the selected raw value,
    // zero point, corrected value, and select code. They remain held
    // until the next accepted strobe. The complete frame remains readable.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            if (scope_close)
                window <= 1'b0;
            else if (scope_open)
                window <= 1'b1;

            // Registered readback advances without another sample request.
            readback_valid <= held_valid;
            readback_data <= held_value;

            if (take_sample) begin
                snapshot_valid <= {CHANNELS{1'b1}};
                held_valid <= 1'b1;
                held_sel <= i_sel;
                held_raw <= selected_feature;
                held_zero <= selected_zero;
                held_value <= selected_feature - selected_zero;
            end
        end
    end

    // Universality within the latched observation window, expressed
    // against the preceding enabled cycle's selected snapshot entry.
    always @(posedge clk) begin
        if (pv && window && $past(i_ce && held_valid))
            assert (readback_valid &&
                    (readback_data ==
                     $past(snapshot_data[held_sel] - snapshot_zero[held_sel])));
    end
endmodule
