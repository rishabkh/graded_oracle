module cpld_bank_programmer #(
    parameter integer ENTRIES = 32'd32,
    parameter integer WORD_W  = 32'd16
) (
    input  wire                     clk,
    input  wire                     i_ce,
    input  wire                     scope_q,
    input  wire                     scope_r,
    output wire [ENTRIES-1:0]       write_strobe,
    output wire [WORD_W-1:0]        write_addr,
    output wire [WORD_W-1:0]        write_data,
    output reg                      finish_event
);
    localparam [1:0] PH_ARM    = 2'd0;
    localparam [1:0] PH_DECODE = 2'd1;
    localparam [1:0] PH_START  = 2'd2;
    localparam [1:0] PH_FIRE   = 2'd3;

    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE =
        {{(WORD_W-32'd1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] LAST_ADDR = ENTRIES - 32'd1;
    localparam [ENTRIES-1:0] SELECT_ZERO = {ENTRIES{1'b0}};
    localparam [ENTRIES-1:0] SELECT_ONE =
        {{(ENTRIES-32'd1){1'b0}}, 1'b1};

    reg [1:0] phase;
    reg past_valid;
    reg window;

    reg [WORD_W-1:0] scan_addr;
    reg [WORD_W-1:0] held_addr;
    reg [WORD_W-1:0] held_data;
    reg [WORD_W-1:0] next_word;
    reg [ENTRIES-1:0] decoded_select;
    reg [WORD_W-1:0] bank [0:ENTRIES-1];

    // Modular, payload-weighted receipts for the programming stages.
    reg [WORD_W-1:0] arm_sum;
    reg [WORD_W-1:0] decode_sum;
    reg [WORD_W-1:0] start_sum;
    reg [WORD_W-1:0] finish_sum;

    wire fire_enable;
    assign fire_enable = i_ce && (phase == PH_FIRE);
    assign write_strobe = decoded_select & {ENTRIES{fire_enable}};
    assign write_addr = held_addr;
    assign write_data = held_data;

    initial begin
        phase          = PH_ARM;
        past_valid     = 1'b0;
        window         = 1'b0;
        finish_event   = 1'b0;
        scan_addr      = WORD_ZERO;
        held_addr      = WORD_ZERO;
        held_data      = WORD_ZERO;
        next_word      = WORD_ONE;
        decoded_select = SELECT_ZERO;
        arm_sum        = WORD_ZERO;
        decode_sum     = WORD_ZERO;
        start_sum      = WORD_ZERO;
        finish_sum     = WORD_ZERO;
    end

    // This is an autonomous round-robin programming engine, not an
    // externally requested command interface. i_ce pauses the whole engine.
    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;
            if (scope_q)
                window <= 1'b1;
            else if (scope_r)
                window <= 1'b0;

            finish_event <= 1'b0;

            case (phase)
                PH_ARM: begin
                    held_addr <= scan_addr;
                    held_data <= next_word;
                    arm_sum   <= arm_sum + next_word;
                    phase     <= PH_DECODE;
                end

                PH_DECODE: begin
                    decoded_select <= SELECT_ONE << held_addr;
                    decode_sum     <= decode_sum + held_data;
                    phase          <= PH_START;
                end

                PH_START: begin
                    start_sum <= start_sum + held_data;
                    phase     <= PH_FIRE;
                end

                PH_FIRE: begin
                    finish_sum     <= finish_sum + held_data;
                    finish_event   <= 1'b1;
                    decoded_select <= SELECT_ZERO;
                    next_word      <= next_word + WORD_ONE;
                    if (scan_addr == LAST_ADDR)
                        scan_addr <= WORD_ZERO;
                    else
                        scan_addr <= scan_addr + WORD_ONE;
                    phase <= PH_ARM;
                end
            endcase
        end
    end

    // Captured address and data remain unchanged through the firing edge.
    // One registered selection bit routes the single fire enable to a word.
    genvar g;
    generate
        for (g = 32'd0; g < ENTRIES; g = g + 32'd1) begin : bank_words
            initial bank[g] = WORD_ZERO;
            always @(posedge clk) begin
                if (write_strobe[g])
                    bank[g] <= held_data;
            end
        end
    endgenerate

    // Within the latched scope, a finish edge requires matching receipts
    // from arm, address decoding, and start for the completed write stream.
    always @(posedge clk) begin
        if (past_valid && window && $rose(finish_event))
            assert ((arm_sum == finish_sum) &&
                    (decode_sum == finish_sum) &&
                    (start_sum == finish_sum));
    end
endmodule