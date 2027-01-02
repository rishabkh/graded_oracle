module intersection_epoch_flops #(
    parameter integer WORD_W = 32,
    parameter [WORD_W-1:0] PHASE_TICKS = WORD_W'(32'd6)
) (
    input  wire clk,
    input  wire i_ce,
    output wire o_main_green,
    output wire o_main_amber,
    output wire o_side_green,
    output wire o_side_amber,
    output wire [WORD_W-1:0] o_phase_epoch,
    output wire [WORD_W-1:0] o_checked_epoch
);
    // Legal configurations have WORD_W >= 8 and PHASE_TICKS >= 1.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] EPOCH_MASK = WORD_W'(32'ha5a5_5a5a);
    localparam [WORD_W-1:0] EPOCH_BIAS = WORD_W'(32'h0102_0304);
    localparam integer ROT = WORD_W / 4;
    localparam [WORD_W-1:0] INIT_B = EPOCH_MASK + EPOCH_BIAS;
    localparam [WORD_W-1:0] INIT_C =
        {INIT_B[ROT-1:0], INIT_B[WORD_W-1:ROT]};

    typedef enum logic [1:0] {
        MAIN_GREEN = 2'b00,
        MAIN_AMBER = 2'b01,
        SIDE_GREEN = 2'b10,
        SIDE_AMBER = 2'b11
    } state_t;

    state_t state;
    reg [WORD_W-1:0] tick_count;
    reg armed;

    // These banks hold redundant representations of one epoch,
    // not separate queued items. Each downstream bank captures a
    // look-ahead value derived from its immediate predecessor.
    reg [WORD_W-1:0] epoch;
    reg [WORD_W-1:0] tap_a;
    reg [WORD_W-1:0] tap_b;
    reg [WORD_W-1:0] tap_c;
    reg [WORD_W-1:0] audit_epoch;

    wire phase_last = (tick_count == (PHASE_TICKS - ONE));
    wire advance_epoch = i_ce && phase_last;

    wire [WORD_W-1:0] epoch_from_a = tap_a ^ EPOCH_MASK;
    wire [WORD_W-1:0] epoch_from_b =
        (tap_b - EPOCH_BIAS) ^ EPOCH_MASK;
    wire [WORD_W-1:0] unrotated_c =
        {tap_c[WORD_W-ROT-1:0], tap_c[WORD_W-1:WORD_W-ROT]};

    wire [WORD_W-1:0] epoch_next = epoch + ONE;
    wire [WORD_W-1:0] tap_a_next = epoch_next ^ EPOCH_MASK;
    wire [WORD_W-1:0] tap_b_next =
        ((epoch_from_a + ONE) ^ EPOCH_MASK) + EPOCH_BIAS;
    wire [WORD_W-1:0] tap_c_before_rotation =
        ((epoch_from_b + ONE) ^ EPOCH_MASK) + EPOCH_BIAS;
    wire [WORD_W-1:0] tap_c_next =
        {tap_c_before_rotation[ROT-1:0],
         tap_c_before_rotation[WORD_W-1:ROT]};
    wire [WORD_W-1:0] audit_next =
        ((unrotated_c - EPOCH_BIAS) ^ EPOCH_MASK) + ONE;

    // Feedback muxes implement the common hold condition at the D inputs.
    wire [WORD_W-1:0] epoch_d = advance_epoch ? epoch_next : epoch;
    wire [WORD_W-1:0] tap_a_d = advance_epoch ? tap_a_next : tap_a;
    wire [WORD_W-1:0] tap_b_d = advance_epoch ? tap_b_next : tap_b;
    wire [WORD_W-1:0] tap_c_d = advance_epoch ? tap_c_next : tap_c;
    wire [WORD_W-1:0] audit_d = advance_epoch ? audit_next : audit_epoch;

    initial begin
        state = MAIN_GREEN;
        tick_count = ZERO;
        armed = 1'b0;
        epoch = ZERO;
        tap_a = EPOCH_MASK;
        tap_b = INIT_B;
        tap_c = INIT_C;
        audit_epoch = ZERO;
    end

    // Explicit banks of positive-edge, single-bit D flip-flops.
    genvar bit_index;
    generate
        for (bit_index = 0; bit_index < WORD_W; bit_index = bit_index + 1) begin : g_dff
            always @(posedge clk) begin
                epoch[bit_index] <= epoch_d[bit_index];
                tap_a[bit_index] <= tap_a_d[bit_index];
                tap_b[bit_index] <= tap_b_d[bit_index];
                tap_c[bit_index] <= tap_c_d[bit_index];
                audit_epoch[bit_index] <= audit_d[bit_index];
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (i_ce) begin
            if (phase_last) begin
                tick_count <= ZERO;
                case (state)
                    MAIN_GREEN: state <= MAIN_AMBER;
                    MAIN_AMBER: state <= SIDE_GREEN;
                    SIDE_GREEN: state <= SIDE_AMBER;
                    SIDE_AMBER: state <= MAIN_GREEN;
                endcase
                // Q is entry into SIDE_GREEN. Arming is permanent.
                if (state == MAIN_AMBER)
                    armed <= 1'b1;
            end else begin
                tick_count <= tick_count + ONE;
            end
        end
    end

    assign o_main_green = (state == MAIN_GREEN);
    assign o_main_amber = (state == MAIN_AMBER);
    assign o_side_green = (state == SIDE_GREEN);
    assign o_side_amber = (state == SIDE_AMBER);
    assign o_phase_epoch = epoch;
    assign o_checked_epoch = audit_epoch;

    assert property (!armed || (audit_epoch == epoch));
endmodule
