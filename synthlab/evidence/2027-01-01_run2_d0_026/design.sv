module dsp_address_burst #(
    parameter integer ENTRIES = 32,
    parameter logic [63:0] BURST_WORDS = 64'd8,
    parameter integer SLOT_W = $clog2(ENTRIES)
) (
    input  wire clk,
    input  wire i_ce,

    input  wire cfg_valid,
    output wire cfg_ready,
    input  wire [SLOT_W-1:0] cfg_slot,
    input  wire [63:0] cfg_address,
    input  wire [63:0] cfg_index,
    input  wire [63:0] cfg_modifier,
    input  wire [63:0] cfg_base,
    input  wire [63:0] cfg_length,
    input  wire cfg_reverse,

    input  wire cmd_valid,
    output wire cmd_ready,
    input  wire [SLOT_W-1:0] cmd_slot,

    output wire out_valid,
    input  wire out_ready,
    output wire [63:0] out_source_address,
    output wire [63:0] out_dsp_address,
    output wire burst_done
);
    // ENTRIES is a power of two, at least two; BURST_WORDS is positive.
    // Each descriptor pairs a linear, eight-byte source walker with a
    // programmable DSP destination walker. Length zero selects linear mode;
    // otherwise the circular length must be a power of two.
    typedef enum logic [1:0] {
        IDLE      = 2'b00,
        ACTIVE    = 2'b01,
        WRITEBACK = 2'b10,
        DONE      = 2'b11
    } state_t;
    state_t state;

    logic [63:0] address_file  [0:ENTRIES-1];
    logic [63:0] index_file    [0:ENTRIES-1];
    logic [63:0] modifier_file [0:ENTRIES-1];
    logic [63:0] base_file     [0:ENTRIES-1];
    logic [63:0] length_file   [0:ENTRIES-1];
    logic        reverse_file [0:ENTRIES-1];

    logic [SLOT_W-1:0] active_slot;
    logic [63:0] origin, linear_addr, stop_addr;
    logic [63:0] byte_index, emitted;
    logic [63:0] dsp_index, dsp_modifier, dsp_base, dsp_length;
    logic dsp_reverse;
    logic window;

    // Reverse the index bits belonging to the configured circular region.
    // Linear mode reverses all 64 bits when reversal is selected.
    function automatic [63:0] reverse_ring(
        input [63:0] value,
        input [63:0] length
    );
        reg [63:0] result;
        integer bit_number;
        begin
            result = 64'd0;
            for (bit_number = 0; bit_number < 64; bit_number = bit_number + 1) begin
                if ((length == 64'd0) ||
                    ((64'd1 << bit_number) < length))
                    result = (result << 64'd1) |
                             ((value >> bit_number) & 64'd1);
            end
            reverse_ring = result;
        end
    endfunction

    wire cfg_length_ok = (cfg_length == 64'd0) ||
                         ((cfg_length & (cfg_length - 64'd1)) == 64'd0);

    assign cfg_ready = i_ce && (state == IDLE) && cfg_length_ok;
    assign cmd_ready = i_ce && (state == IDLE) && !cfg_valid;

    // Handshakes occur only on enabled edges. Valid never depends on ready.
    assign out_valid = i_ce && (state == ACTIVE) &&
                       (linear_addr != stop_addr);
    assign out_source_address = linear_addr;
    assign out_dsp_address = dsp_base +
                             (dsp_reverse ? reverse_ring(dsp_index, dsp_length)
                                          : dsp_index);
    assign burst_done = i_ce && (state == DONE);

    initial begin
        state = IDLE;
        active_slot = {SLOT_W{1'b0}};
        origin = 64'd0;
        linear_addr = 64'd0;
        stop_addr = BURST_WORDS << 64'd3;
        byte_index = 64'd0;
        emitted = 64'd0;
        dsp_index = 64'd0;
        dsp_modifier = 64'd8;
        dsp_base = 64'd0;
        dsp_length = 64'd64;
        dsp_reverse = 1'b0;
        window = 1'b0;
        for (integer entry_number = 0; entry_number < ENTRIES;
             entry_number = entry_number + 1) begin
            address_file[entry_number] = 64'd0;
            index_file[entry_number] = 64'd0;
            modifier_file[entry_number] = 64'd8;
            base_file[entry_number] = 64'd0;
            length_file[entry_number] = 64'd64;
            reverse_file[entry_number] = 1'b0;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (state)
                IDLE: begin
                    if (cfg_valid && cfg_ready) begin
                        address_file[cfg_slot] <= cfg_address;
                        index_file[cfg_slot] <= (cfg_length == 64'd0)
                            ? cfg_index
                            : (cfg_index & (cfg_length - 64'd1));
                        modifier_file[cfg_slot] <= cfg_modifier;
                        base_file[cfg_slot] <= cfg_base;
                        length_file[cfg_slot] <= cfg_length;
                        reverse_file[cfg_slot] <= cfg_reverse;
                    end else if (cmd_valid && cmd_ready) begin
                        active_slot <= cmd_slot;
                        origin <= address_file[cmd_slot];
                        linear_addr <= address_file[cmd_slot];
                        stop_addr <= address_file[cmd_slot] +
                                     (BURST_WORDS << 64'd3);
                        byte_index <= 64'd0;
                        emitted <= 64'd0;
                        dsp_index <= index_file[cmd_slot];
                        dsp_modifier <= modifier_file[cmd_slot];
                        dsp_base <= base_file[cmd_slot];
                        dsp_length <= length_file[cmd_slot];
                        dsp_reverse <= reverse_file[cmd_slot];
                        window <= 1'b1;
                        state <= ACTIVE;
                    end
                end

                ACTIVE: begin
                    if (linear_addr == stop_addr) begin
                        state <= WRITEBACK;
                    end else if (out_ready) begin
                        linear_addr <= linear_addr + 64'd8;
                        byte_index <= byte_index + 64'd8;
                        emitted <= emitted + 64'd1;
                        if (dsp_length == 64'd0)
                            dsp_index <= dsp_index + dsp_modifier;
                        else
                            dsp_index <= (dsp_index + dsp_modifier) &
                                         (dsp_length - 64'd1);
                        if ((linear_addr + 64'd8) == stop_addr)
                            state <= WRITEBACK;
                    end
                end

                WRITEBACK: begin
                    address_file[active_slot] <= linear_addr;
                    index_file[active_slot] <= dsp_index;
                    state <= DONE;
                end

                DONE: begin
                    window <= 1'b0;
                    state <= IDLE;
                end
            endcase
        end
    end

    // Between command acceptance and completion, at most BURST_WORDS
    // address pairs may be transferred.
    always @(*) begin
        if (window)
            assert (emitted <= BURST_WORDS);
    end
endmodule
