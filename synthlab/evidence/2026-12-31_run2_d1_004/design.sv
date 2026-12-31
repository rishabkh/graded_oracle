module dco_trim_distributor #(
    parameter integer CODE_BITS = 16,
    parameter integer BANKS = 7
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         ce,
    input  wire                         begin_search,
    input  wire [CODE_BITS-1:0]         target,
    input  wire                         decision_valid,
    input  wire                         decision_accept,
    input  wire [CODE_BITS-1:0]         decision_mask,
    output wire [BANKS*CODE_BITS-1:0]   bank_codes,
    output wire [BANKS*CODE_BITS-1:0]   bank_masks,
    output reg  [CODE_BITS-1:0]         residual,
    output reg  [CODE_BITS-1:0]         selected
);
    localparam [CODE_BITS-1:0] ZERO = {CODE_BITS{1'b0}};
    reg  [CODE_BITS-1:0] bank [0:BANKS-1];
    wire [CODE_BITS-1:0] routing [0:BANKS-1];
    wire [CODE_BITS-1:0] applied =
        decision_accept ? decision_mask : ZERO;
    integer init_bank;
    integer write_bank;
    integer sum_bank;
    genvar bank_index, weight_index;
    generate
        for (bank_index = 0; bank_index < BANKS; bank_index = bank_index + 1) begin : readback
            assign bank_codes[bank_index*CODE_BITS +: CODE_BITS] = bank[bank_index];
            assign bank_masks[bank_index*CODE_BITS +: CODE_BITS] = routing[bank_index];
            for (weight_index = 0; weight_index < CODE_BITS;
                 weight_index = weight_index + 1) begin : weights
                assign routing[bank_index][weight_index] = ((weight_index % BANKS) == bank_index);
            end
        end
    endgenerate
    always @(*) begin
        selected = ZERO;
        for (sum_bank = 0; sum_bank < BANKS; sum_bank = sum_bank + 1)
            selected = selected + bank[sum_bank];
    end
    initial begin
        residual = ZERO;
        for (init_bank = 0; init_bank < BANKS; init_bank = init_bank + 1)
            bank[init_bank] = ZERO;
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            residual <= ZERO;
            for (write_bank = 0; write_bank < BANKS; write_bank = write_bank + 1)
                bank[write_bank] <= ZERO;
        end else if (ce) begin
            if (begin_search) begin
                residual <= target;
                for (write_bank = 0; write_bank < BANKS; write_bank = write_bank + 1)
                    bank[write_bank] <= ZERO;
            end else if (decision_valid) begin
                residual <= residual - applied;
                for (write_bank = 0; write_bank < BANKS; write_bank = write_bank + 1)
                    bank[write_bank] <= bank[write_bank] | (applied & routing[write_bank]);
            end
        end
    end
endmodule
module dco_band_sar #(
    parameter integer CODE_BITS = 16,
    parameter integer TRIM_BANKS = 7
) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     ce,
    input  wire                     in_valid,
    output wire                     in_ready,
    input  wire [CODE_BITS-1:0]     requested_count,
    output reg                      busy,
    output reg                      out_valid,
    input  wire                     out_ready,
    output wire [CODE_BITS-1:0]     band_code,
    output wire [TRIM_BANKS*CODE_BITS-1:0] trim_bank_codes,
    output wire [CODE_BITS-1:0]     trim_residual,
    output wire [CODE_BITS-1:0]     trim_selected
);
    localparam [CODE_BITS-1:0] ZERO_CODE = {CODE_BITS{1'b0}};
    localparam [CODE_BITS-1:0] ONE_CODE = {{(CODE_BITS-1){1'b0}}, 1'b1};
    localparam [CODE_BITS-1:0] TOP_BIT = {1'b1, {(CODE_BITS-1){1'b0}}};
    localparam [15:0] CODE_LIMIT = CODE_BITS;
    localparam [15:0] LAST_POSITION = CODE_LIMIT - 16'd1;

    reg [CODE_BITS-1:0] reference_count;
    reg [CODE_BITS-1:0] prefix_code;
    reg [CODE_BITS-1:0] trial_code;
    reg [CODE_BITS-1:0] probe_mask;
    reg [15:0]          bit_position;
    reg [CODE_BITS-1:0] measured_count;
    reg                 upper_seen;
    reg [CODE_BITS-1:0] upper_code;
    reg                 before_first_delivery;

    assign in_ready = ce && !busy && !out_valid;
    assign band_code = prefix_code;

    wire take_trial = measured_count <= reference_count;
    wire [CODE_BITS-1:0] chosen_prefix = take_trial ? trial_code : prefix_code;
    wire [15:0] following_position = bit_position + 16'd1;
    wire [CODE_BITS-1:0] following_mask = probe_mask >> 16'd1;
    wire [CODE_BITS-1:0] following_trial = chosen_prefix | following_mask;

    // Ideal additive DCO characterization model: each enabled band bit
    // contributes its binary weight in pulses per reference window.
    // The retained prefix and scheduled probe branch generate the sampled
    // count independently of the registered trial-code presentation.
    wire [CODE_BITS-1:0] following_measurement =
        chosen_prefix + (TOP_BIT >> following_position);
    wire [TRIM_BANKS*CODE_BITS-1:0] trim_routes;
    wire [CODE_BITS-1:0] trim_bank [0:TRIM_BANKS-1];
    wire [CODE_BITS-1:0] trim_mask [0:TRIM_BANKS-1];
    wire trim_start = in_valid && in_ready;
    genvar trim_index;
    generate
        for (trim_index = 0; trim_index < TRIM_BANKS;
             trim_index = trim_index + 1) begin : trim_readback
            assign trim_bank[trim_index] =
                trim_bank_codes[trim_index*CODE_BITS +: CODE_BITS];
            assign trim_mask[trim_index] =
                trim_routes[trim_index*CODE_BITS +: CODE_BITS];
        end
    endgenerate
    dco_trim_distributor #(
        .CODE_BITS(CODE_BITS),
        .BANKS(TRIM_BANKS)
    ) trim_distributor (
        .clk(clk),
        .rst_n(rst_n),
        .ce(ce),
        .begin_search(trim_start),
        .target(requested_count),
        .decision_valid(busy),
        .decision_accept(take_trial),
        .decision_mask(probe_mask),
        .bank_codes(trim_bank_codes),
        .bank_masks(trim_routes),
        .residual(trim_residual),
        .selected(trim_selected)
    );

    initial begin
        busy                  = 1'b0;
        out_valid             = 1'b0;
        reference_count       = ZERO_CODE;
        prefix_code           = ZERO_CODE;
        trial_code            = ZERO_CODE;
        probe_mask            = ZERO_CODE;
        bit_position          = CODE_LIMIT;
        measured_count        = ZERO_CODE;
        upper_seen            = 1'b0;
        upper_code            = ZERO_CODE;
        before_first_delivery = 1'b1;
    end

    // A request starts one MSB-first search. Once accepted, it advances on
    // every enabled clock without requiring more requests or output ready.
    // The completed result remains valid and stable until acknowledged.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy                  <= 1'b0;
            out_valid             <= 1'b0;
            reference_count       <= ZERO_CODE;
            prefix_code           <= ZERO_CODE;
            trial_code            <= ZERO_CODE;
            probe_mask            <= ZERO_CODE;
            bit_position          <= CODE_LIMIT;
            measured_count        <= ZERO_CODE;
            upper_seen            <= 1'b0;
            upper_code            <= ZERO_CODE;
            before_first_delivery <= 1'b1;
        end else if (ce) begin
            if (busy) begin
                prefix_code    <= chosen_prefix;
                trial_code     <= following_trial;
                probe_mask     <= following_mask;
                bit_position   <= following_position;
                measured_count <= following_measurement;

                if (!take_trial) begin
                    upper_seen <= 1'b1;
                    upper_code <= trial_code;
                end

                if (bit_position == LAST_POSITION) begin
                    busy      <= 1'b0;
                    out_valid <= 1'b1;
                end
            end else if (out_valid) begin
                if (out_ready) begin
                    out_valid             <= 1'b0;
                    before_first_delivery <= 1'b0;
                end
            end else if (in_valid) begin
                busy            <= 1'b1;
                out_valid       <= 1'b0;
                reference_count <= requested_count;
                prefix_code     <= ZERO_CODE;
                trial_code      <= TOP_BIT;
                probe_mask      <= TOP_BIT;
                bit_position    <= 16'd0;
                measured_count  <= TOP_BIT;
                upper_seen      <= 1'b0;
                upper_code      <= ZERO_CODE;
            end
        end
    end

    // Before the first result transfer, the retained code is a lower
    // bound and every recorded rejected code is a strict upper bound.
    always @(posedge clk) begin
        if (before_first_delivery) begin
            assert (prefix_code <= reference_count);
            assert (!upper_seen || (reference_count < upper_code));
        end
    end
    always @(posedge clk) begin
        if (before_first_delivery) begin
            assert (({1'b0, trim_residual} + {1'b0, trim_selected}) ==
                    {1'b0, reference_count});
        end
    end
endmodule
