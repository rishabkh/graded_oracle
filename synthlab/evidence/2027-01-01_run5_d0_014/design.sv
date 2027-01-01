module scoped_constellation_lane_mapper #(
    parameter integer WORD_W = 64,
    parameter integer ROM_ENTRIES = 8,
    parameter integer LANE_BITS = 4
) (
    input  wire                       clk,
    input  wire                       i_ce,
    input  wire                       i_valid,
    input  wire [WORD_W-1:0]          i_modulation,
    input  wire [WORD_W-1:0]          i_coded_word,
    input  wire                       i_end_scope,
    output reg                        o_valid,
    output reg signed [WORD_W-1:0]   o_i,
    output reg signed [WORD_W-1:0]   o_q,
    output wire [WORD_W-1:0]         o_pending_units
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(64'd1);
    localparam [WORD_W-1:0] ENTRY_COUNT = WORD_W'(ROM_ENTRIES);
    localparam [WORD_W-1:0] LANE_CAPACITY =
        (ONE << LANE_BITS) - ONE;
    localparam signed [WORD_W-1:0] LEVEL_HI =
        (ONE << (LANE_BITS - 1)) - ONE;
    localparam signed [WORD_W-1:0] LEVEL_LO = WORD_W'(64'd1);

    // Constant I and Q ROMs, with eight entries per table by default.
    // Modulation zero is binary phase modulation; nonzero selects an
    // eight-point rectangular constellation. Each level consumes its
    // absolute magnitude in unit-current DAC lanes.
    wire signed [WORD_W-1:0] i_binary_rom [0:ROM_ENTRIES-1];
    wire signed [WORD_W-1:0] q_binary_rom [0:ROM_ENTRIES-1];
    wire signed [WORD_W-1:0] i_rect_rom   [0:ROM_ENTRIES-1];
    wire signed [WORD_W-1:0] q_rect_rom   [0:ROM_ENTRIES-1];

    genvar g;
    generate
        for (g = 0; g < ROM_ENTRIES; g = g + 1) begin : constellation_rom
            assign i_binary_rom[g] = ((g % 2) == 0)
                                   ? -LEVEL_HI : LEVEL_HI;
            assign q_binary_rom[g] = ZERO;
            assign i_rect_rom[g] = ((g % 4) == 0) ? -LEVEL_HI :
                                   ((g % 4) == 1) ? -LEVEL_LO :
                                   ((g % 4) == 2) ?  LEVEL_HI : LEVEL_LO;
            assign q_rect_rom[g] = ((g % 8) < 4)
                                 ? -LEVEL_HI : LEVEL_HI;
        end
    endgenerate

    function automatic [WORD_W-1:0] magnitude;
        input signed [WORD_W-1:0] level;
        begin
            magnitude = level[WORD_W-1] ? -level : level;
        end
    endfunction

    reg pending_valid;
    reg [WORD_W-1:0] mod_select;
    reg [WORD_W-1:0] coded_word_reg;
    reg past_valid;
    reg before_end;

    // Cumulative allocation and launch accounting wraps modulo 2**WORD_W.
    reg [WORD_W-1:0] issued_i_total;
    reg [WORD_W-1:0] issued_q_total;
    reg [WORD_W-1:0] retired_i_total;
    reg [WORD_W-1:0] retired_q_total;
    reg [WORD_W-1:0] retired_units_total;

    wire [WORD_W-1:0] incoming_index;
    wire [WORD_W-1:0] pending_index;
    wire signed [WORD_W-1:0] incoming_i_level;
    wire signed [WORD_W-1:0] incoming_q_level;
    wire signed [WORD_W-1:0] pending_i_level;
    wire signed [WORD_W-1:0] pending_q_level;
    wire [WORD_W-1:0] incoming_i_units;
    wire [WORD_W-1:0] incoming_q_units;
    wire [WORD_W-1:0] pending_i_units;
    wire [WORD_W-1:0] pending_q_units;

    assign incoming_index = i_coded_word % ENTRY_COUNT;
    assign pending_index = coded_word_reg % ENTRY_COUNT;

    assign incoming_i_level = (i_modulation == ZERO)
                            ? i_binary_rom[incoming_index]
                            : i_rect_rom[incoming_index];
    assign incoming_q_level = (i_modulation == ZERO)
                            ? q_binary_rom[incoming_index]
                            : q_rect_rom[incoming_index];
    assign pending_i_level = (mod_select == ZERO)
                           ? i_binary_rom[pending_index]
                           : i_rect_rom[pending_index];
    assign pending_q_level = (mod_select == ZERO)
                           ? q_binary_rom[pending_index]
                           : q_rect_rom[pending_index];

    assign incoming_i_units = i_valid ? magnitude(incoming_i_level) : ZERO;
    assign incoming_q_units = i_valid ? magnitude(incoming_q_level) : ZERO;
    assign pending_i_units = pending_valid ? magnitude(pending_i_level) : ZERO;
    assign pending_q_units = pending_valid ? magnitude(pending_q_level) : ZERO;

    // Outstanding DAC-lane occupancy for the buffered symbol.
    assign o_pending_units = issued_i_total + issued_q_total
                           - retired_units_total;

    initial begin
        pending_valid = 1'b0;
        mod_select = ZERO;
        coded_word_reg = ZERO;
        past_valid = 1'b0;
        before_end = 1'b1;
        issued_i_total = ZERO;
        issued_q_total = ZERO;
        retired_i_total = ZERO;
        retired_q_total = ZERO;
        retired_units_total = ZERO;
        o_valid = 1'b0;
        o_i = ZERO;
        o_q = ZERO;
    end

    // There is no backpressure handshake: every i_valid sample on an
    // enabled edge is accepted. The previous sample launches on that same
    // edge, even when i_valid is low. Outputs are sampled on enabled edges.
    // Deasserting i_ce freezes every state register.
    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;
            if (i_end_scope)
                before_end <= 1'b0;

            issued_i_total <= issued_i_total + incoming_i_units;
            issued_q_total <= issued_q_total + incoming_q_units;
            retired_i_total <= retired_i_total + pending_i_units;
            retired_q_total <= retired_q_total + pending_q_units;
            retired_units_total <= retired_units_total
                                 + pending_i_units + pending_q_units;

            o_valid <= pending_valid;
            o_i <= pending_valid ? pending_i_level : ZERO;
            o_q <= pending_valid ? pending_q_level : ZERO;

            pending_valid <= i_valid;
            if (i_valid) begin
                mod_select <= i_modulation;
                coded_word_reg <= i_coded_word;
            end
        end
    end

    // Before the first end event, an unchanged modulation selection must
    // leave the occupancy's overflow portion unchanged. The accompanying
    // bound makes the at-most-15 lane requirement explicit at default sizes.
    always @(posedge clk) begin
        if (past_valid && before_end && $stable(mod_select))
            assert ($stable(o_pending_units[WORD_W-1:LANE_BITS])
                    && (o_pending_units <= LANE_CAPACITY));
    end
endmodule
