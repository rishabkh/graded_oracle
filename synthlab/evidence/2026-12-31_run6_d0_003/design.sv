module serial_dma_burst_issue #(
    parameter integer WORD_W = 32
) (
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire                  cmd_valid,
    output wire                  cmd_ready,
    input  wire [WORD_W-1:0]     cmd_base_word,
    input  wire [WORD_W-1:0]     cmd_beats,

    output wire                  rd_valid,
    input  wire                  rd_ready,
    output wire [WORD_W-1:0]     rd_word_addr,
    output wire                  busy,
    output reg                   burst_done
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE  = {{(WORD_W-1){1'b0}}, 1'b1};

    reg [WORD_W-1:0] beats_remaining;
    reg [WORD_W-1:0] burst_beats;
    reg [WORD_W-1:0] beats_issued;
    reg [WORD_W-1:0] base_word;
    reg [WORD_W-1:0] cursor;
    reg [WORD_W-1:0] limit_word;

    // Read-address issuing side of a serial-channel DMA engine.
    // Addresses are word indices and wrap at the address width.
    // Completion means every address beat has been accepted.
    assign busy         = (beats_remaining != ZERO);
    assign cmd_ready    = !busy;
    assign rd_valid     = busy;
    assign rd_word_addr = cursor;

    initial begin
        beats_remaining = ZERO;
        burst_beats     = ZERO;
        beats_issued    = ZERO;
        base_word       = ZERO;
        cursor          = ZERO;
        limit_word      = ZERO;
        burst_done      = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            beats_remaining <= ZERO;
            burst_beats     <= ZERO;
            beats_issued    <= ZERO;
            base_word       <= ZERO;
            cursor          <= ZERO;
            limit_word      <= ZERO;
            burst_done      <= 1'b0;
        end else if (cmd_valid && cmd_ready) begin
            beats_remaining <= cmd_beats;
            burst_beats     <= cmd_beats;
            beats_issued    <= ZERO;
            base_word       <= cmd_base_word;
            cursor          <= cmd_base_word;
            limit_word      <= cmd_base_word + cmd_beats;
            // A zero-length command completes without issuing a beat.
            burst_done      <= (cmd_beats == ZERO);
        end else if (rd_valid && rd_ready) begin
            beats_remaining <= beats_remaining - ONE;
            beats_issued    <= beats_issued + ONE;
            cursor          <= cursor + ONE;
            // Address-side completion is independent of the down-counter.
            burst_done      <= ((cursor + ONE) == limit_word);
        end
        // With cmd_valid and rd_ready low, every register holds.
        // Back-pressure also holds rd_valid and rd_word_addr steady.
    end

    // Absence: an active burst and completed burst never coexist.
    always @(*) assert (!(busy && burst_done));
endmodule