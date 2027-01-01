module uart_multidrop_tagged_matcher #(
    parameter integer WORD_W = 64,
    parameter [WORD_W-1:0] DEFAULT_STATION = 64'h000000000000002a
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  cfg_valid,
    input  wire [WORD_W-1:0]     cfg_station,
    input  wire [WORD_W-1:0]     cfg_mask,
    input  wire                  rx_valid,
    input  wire                  rx_is_addr,
    input  wire [WORD_W-1:0]     rx_word,
    output reg                   selected,
    output reg                   out_valid,
    output reg                   accept_data,
    output reg                   reject_data,
    output reg  [WORD_W-1:0]     out_word
);

    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] OCTET_MASK = 64'h00000000000000ff;

    reg [WORD_W-1:0] station_address;
    reg [WORD_W-1:0] address_mask;
    reg [WORD_W-1:0] last_address;
    reg [WORD_W-1:0] address_epoch;
    reg [WORD_W-1:0] station_tag;
    reg [WORD_W-1:0] address_tag;
    reg              address_seen;

    // Parallel interface to a nine-bit-mode UART receiver. The character
    // octet occupies rx_word[7:0]; rx_is_addr is the ninth-bit address mark.
    // Upper word bits are opaque receiver metadata, forwarded with data.
    // All valid characters on enabled edges are consumed without buffering.
    // out_valid reports a data disposition; accept_data enables reception,
    // while reject_data reports a character filtered from this station.
    // Outputs are sampled on enabled edges and hold during clock-enable idle.

    wire incoming_address = rx_valid && rx_is_addr;
    wire [WORD_W-1:0] rx_address = rx_word & OCTET_MASK;
    wire [WORD_W-1:0] effective_station =
        cfg_valid ? (cfg_station & OCTET_MASK) : station_address;
    wire [WORD_W-1:0] effective_mask =
        cfg_valid ? (cfg_mask & OCTET_MASK) : address_mask;
    wire [WORD_W-1:0] effective_address =
        incoming_address ? rx_address : last_address;
    wire [WORD_W-1:0] next_epoch = address_epoch + ONE;

    // Both comparison operands carry the same modular epoch offset.
    // The selection path compares tags; the rejection path independently
    // checks the unencoded address against the configured station and mask.
    wire [WORD_W-1:0] incoming_tag =
        (rx_address & effective_mask) + address_epoch;
    wire [WORD_W-1:0] current_reference =
        cfg_valid
            ? ((effective_station & effective_mask) + address_epoch)
            : station_tag;

    initial begin
        station_address = DEFAULT_STATION & OCTET_MASK;
        address_mask    = OCTET_MASK;
        last_address    = ZERO;
        address_epoch   = ZERO;
        station_tag     = DEFAULT_STATION & OCTET_MASK;
        address_tag     = ZERO;
        address_seen    = 1'b0;
        selected        = 1'b0;
        out_valid       = 1'b0;
        accept_data     = 1'b0;
        reject_data     = 1'b0;
        out_word        = ZERO;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            out_valid   <= 1'b0;
            accept_data <= 1'b0;
            reject_data <= 1'b0;

            // Configuration and address characters refresh both tagged
            // operands. Epoch arithmetic intentionally wraps at WORD_W bits.
            if (cfg_valid || incoming_address) begin
                station_address <= effective_station;
                address_mask    <= effective_mask;
                last_address    <= effective_address;
                address_epoch   <= next_epoch;
                station_tag     <=
                    (effective_station & effective_mask) + next_epoch;
                address_tag     <=
                    (effective_address & effective_mask) + next_epoch;

                if (incoming_address) begin
                    address_seen <= 1'b1;
                    selected     <= (incoming_tag == current_reference);
                end else begin
                    // Reconfiguration requires a fresh address character.
                    address_seen <= 1'b0;
                    selected     <= 1'b0;
                end
            end

            if (rx_valid && !rx_is_addr) begin
                out_valid <= 1'b1;
                out_word  <= rx_word;
                // A simultaneous configuration consumes and explicitly
                // rejects this data character; it is never silently lost.
                if (cfg_valid) begin
                    accept_data <= 1'b0;
                    reject_data <= 1'b1;
                end else begin
                    accept_data <= selected;
                    reject_data <= !address_seen ||
                        ((last_address & address_mask) !=
                         (station_address & address_mask));
                end
            end
        end
    end

    always @(posedge clk)
        if (out_valid) assert (!(accept_data && reject_data));

endmodule
