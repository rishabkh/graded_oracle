module process_monitor_egress #(
    parameter integer ENTRIES = 4
) (
    input  wire               clk,
    input  wire               request_accepted,
    input  wire               in_valid,
    output wire               in_ready,
    input  wire signed [63:0] in_sine,
    input  wire signed [63:0] in_cosine,
    output wire               out_valid,
    input  wire               out_ready,
    output wire signed [63:0] out_sine,
    output wire signed [63:0] out_cosine,
    output reg [63:0]          accepted_count,
    output reg [63:0]          staged_count,
    output reg [63:0]          completed_count,
    output reg [63:0]          stored_count,
    output reg [63:0]          blocked_cycles,
    output reg [63:0]          blocked_events,
    output reg [$clog2(ENTRIES+1)-1:0] level,
    output wire [$clog2(ENTRIES+1)-1:0] available,
    output reg                full,
    output reg                empty
);
    localparam integer ADDR_W = $clog2(ENTRIES);
    localparam integer COUNT_W = $clog2(ENTRIES+1);
    localparam [COUNT_W-1:0] CAPACITY = ENTRIES;
    reg [ADDR_W-1:0] write_index;
    reg [ADDR_W-1:0] read_index;
    reg signed [63:0] sine_mem [0:ENTRIES-1];
    reg signed [63:0] cosine_mem [0:ENTRIES-1];
    reg was_blocked;

    wire take = in_valid && in_ready;
    wire send = out_valid && out_ready;
    wire bypass = empty && take && send;
    wire enqueue = take && !bypass;
    wire dequeue = send && !empty;
    wire blocked = in_valid && !in_ready;

    assign in_ready = !full || send;
    assign out_valid = !empty || in_valid;
    assign out_sine = empty ?
        in_sine : sine_mem[read_index];
    assign out_cosine = empty ?
        in_cosine : cosine_mem[read_index];
    assign available = CAPACITY - level;

    reg [ADDR_W-1:0] next_write_index;
    reg [ADDR_W-1:0] next_read_index;
    reg [COUNT_W-1:0] next_level;
    reg next_full;
    reg next_empty;
    always @(*) begin
        next_write_index = write_index;
        next_read_index = read_index;
        next_level = level;
        if (enqueue) begin
            if (write_index == ENTRIES-1)
                next_write_index = {ADDR_W{1'b0}};
            else
                next_write_index = write_index + 1'b1;
        end
        if (dequeue) begin
            if (read_index == ENTRIES-1)
                next_read_index = {ADDR_W{1'b0}};
            else
                next_read_index = read_index + 1'b1;
        end
        case ({take, send})
            2'b10: next_level = level + 1'b1;
            2'b01: next_level = level - 1'b1;
            default: next_level = level;
        endcase
        next_full = (next_level == CAPACITY);
        next_empty = (next_level == {COUNT_W{1'b0}});
    end

    initial begin
        write_index = {ADDR_W{1'b0}};
        read_index = {ADDR_W{1'b0}};
        level = {COUNT_W{1'b0}};
        full = 1'b0;
        empty = 1'b1;
        accepted_count = 64'd0;
        staged_count = 64'd0;
        completed_count = 64'd0;
        stored_count = 64'd0;
        blocked_cycles = 64'd0;
        blocked_events = 64'd0;
        was_blocked = 1'b0;
    end

    genvar ei;
    generate
        for (ei = 0; ei < ENTRIES; ei = ei + 1) begin : init_egress
            initial begin
                sine_mem[ei] = 64'sd0;
                cosine_mem[ei] = 64'sd0;
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (request_accepted)
            accepted_count <= accepted_count + 64'd1;
        if (take)
            staged_count <= staged_count + 64'd1;
        if (send)
            completed_count <= completed_count + 64'd1;
        if (enqueue) begin
            sine_mem[write_index] <= in_sine;
            cosine_mem[write_index] <= in_cosine;
            stored_count <= stored_count + 64'd1;
        end
        if (blocked)
            blocked_cycles <= blocked_cycles + 64'd1;
        if (blocked && !was_blocked)
            blocked_events <= blocked_events + 64'd1;
        was_blocked <= blocked;
        if (take || send) begin
            write_index <= next_write_index;
            read_index <= next_read_index;
            level <= next_level;
            full <= next_full;
            empty <= next_empty;
        end
    end
endmodule

module process_monitor_nco #(
    parameter [63:0] DEPTH = 64'd256,
    parameter [63:0] TABLE_ENTRIES = 64'd256,
    parameter integer EGRESS_ENTRIES = 4
) (
    input  wire               clk,
    input  wire               in_valid,
    output wire               in_ready,
    input  wire [63:0]        in_phase_step,
    input  wire               in_begin_window,
    input  wire               in_end_window,
    output wire               out_valid,
    input  wire               out_ready,
    output wire signed [63:0] out_sine,
    output wire signed [63:0] out_cosine,
    output reg                retire_toggle,
    output wire [63:0]         accepted_samples,
    output wire [63:0]         staged_samples,
    output wire [63:0]         completed_samples,
    output wire [63:0]         egress_memory_writes,
    output wire [63:0]         egress_blocked_cycles,
    output wire [63:0]         egress_blocked_events,
    output wire [63:0]         pending_samples,
    output wire [$clog2(EGRESS_ENTRIES+1)-1:0] egress_level,
    output wire [$clog2(EGRESS_ENTRIES+1)-1:0] egress_available
);
    // TABLE_ENTRIES is a power of two, divisible by four, at most 256.
    // Every accepted sampling request advances phase and queues one pair.
    localparam integer PTR_AW = $clog2(DEPTH);
    localparam integer ROM_AW = $clog2(TABLE_ENTRIES);

    typedef enum logic [0:0] {
        EMPTY  = 1'b0,
        QUEUED = 1'b1
    } state_t;
    state_t state;

    reg [63:0] phase;
    reg [63:0] wptr;
    reg [63:0] rptr;
    reg        wlap;
    reg        rlap;
    reg [63:0] fill;
    reg        scope_window;
    reg        past_valid;

    reg signed [63:0] sine_rom [0:TABLE_ENTRIES-64'd1];
    reg signed [63:0] sine_fifo [0:DEPTH-64'd1];
    reg signed [63:0] cosine_fifo [0:DEPTH-64'd1];

    // Rounded quarter-wave sine values, with signed 64-bit sample words.
    function automatic signed [63:0] quarter_sine(input [63:0] n);
        begin
            case (n)
                64'd0:  quarter_sine = 64'sd0;
                64'd1:  quarter_sine = 64'sd804;
                64'd2:  quarter_sine = 64'sd1608;
                64'd3:  quarter_sine = 64'sd2410;
                64'd4:  quarter_sine = 64'sd3212;
                64'd5:  quarter_sine = 64'sd4011;
                64'd6:  quarter_sine = 64'sd4808;
                64'd7:  quarter_sine = 64'sd5602;
                64'd8:  quarter_sine = 64'sd6393;
                64'd9:  quarter_sine = 64'sd7179;
                64'd10: quarter_sine = 64'sd7962;
                64'd11: quarter_sine = 64'sd8739;
                64'd12: quarter_sine = 64'sd9512;
                64'd13: quarter_sine = 64'sd10278;
                64'd14: quarter_sine = 64'sd11039;
                64'd15: quarter_sine = 64'sd11793;
                64'd16: quarter_sine = 64'sd12539;
                64'd17: quarter_sine = 64'sd13279;
                64'd18: quarter_sine = 64'sd14010;
                64'd19: quarter_sine = 64'sd14732;
                64'd20: quarter_sine = 64'sd15446;
                64'd21: quarter_sine = 64'sd16151;
                64'd22: quarter_sine = 64'sd16846;
                64'd23: quarter_sine = 64'sd17530;
                64'd24: quarter_sine = 64'sd18204;
                64'd25: quarter_sine = 64'sd18868;
                64'd26: quarter_sine = 64'sd19519;
                64'd27: quarter_sine = 64'sd20159;
                64'd28: quarter_sine = 64'sd20787;
                64'd29: quarter_sine = 64'sd21403;
                64'd30: quarter_sine = 64'sd22005;
                64'd31: quarter_sine = 64'sd22594;
                64'd32: quarter_sine = 64'sd23170;
                64'd33: quarter_sine = 64'sd23731;
                64'd34: quarter_sine = 64'sd24279;
                64'd35: quarter_sine = 64'sd24811;
                64'd36: quarter_sine = 64'sd25329;
                64'd37: quarter_sine = 64'sd25832;
                64'd38: quarter_sine = 64'sd26319;
                64'd39: quarter_sine = 64'sd26790;
                64'd40: quarter_sine = 64'sd27245;
                64'd41: quarter_sine = 64'sd27683;
                64'd42: quarter_sine = 64'sd28105;
                64'd43: quarter_sine = 64'sd28510;
                64'd44: quarter_sine = 64'sd28898;
                64'd45: quarter_sine = 64'sd29268;
                64'd46: quarter_sine = 64'sd29621;
                64'd47: quarter_sine = 64'sd29956;
                64'd48: quarter_sine = 64'sd30273;
                64'd49: quarter_sine = 64'sd30571;
                64'd50: quarter_sine = 64'sd30852;
                64'd51: quarter_sine = 64'sd31113;
                64'd52: quarter_sine = 64'sd31356;
                64'd53: quarter_sine = 64'sd31580;
                64'd54: quarter_sine = 64'sd31785;
                64'd55: quarter_sine = 64'sd31971;
                64'd56: quarter_sine = 64'sd32138;
                64'd57: quarter_sine = 64'sd32285;
                64'd58: quarter_sine = 64'sd32412;
                64'd59: quarter_sine = 64'sd32521;
                64'd60: quarter_sine = 64'sd32609;
                64'd61: quarter_sine = 64'sd32678;
                64'd62: quarter_sine = 64'sd32728;
                64'd63: quarter_sine = 64'sd32757;
                64'd64: quarter_sine = 64'sd32767;
                default: quarter_sine = 64'sd0;
            endcase
        end
    endfunction

    function automatic signed [63:0] waveform(input [63:0] table_index);
        reg [63:0] angle;
        begin
            angle = (table_index * 64'd256) / TABLE_ENTRIES;
            case (angle[7:6])
                2'b00: waveform = quarter_sine(angle);
                2'b01: waveform = quarter_sine(64'd128 - angle);
                2'b10: waveform = -quarter_sine(angle - 64'd128);
                2'b11: waveform = -quarter_sine(64'd256 - angle);
            endcase
        end
    endfunction

    genvar ri;
    generate
        for (ri = 0; ri < TABLE_ENTRIES; ri = ri + 1) begin : init_rom
            initial sine_rom[ri] = waveform(ri);
        end
    endgenerate

    genvar fi;
    generate
        for (fi = 0; fi < DEPTH; fi = fi + 1) begin : init_fifo
            initial begin
                sine_fifo[fi] = 64'sd0;
                cosine_fifo[fi] = 64'sd0;
            end
        end
    endgenerate

    initial begin
        state = EMPTY;
        phase = 64'd0;
        wptr = 64'd0;
        rptr = 64'd0;
        wlap = 1'b0;
        rlap = 1'b0;
        fill = 64'd0;
        scope_window = 1'b0;
        past_valid = 1'b0;
        retire_toggle = 1'b0;
    end

    wire pointer_full = (wptr == rptr) && (wlap != rlap);
    assign in_ready = !pointer_full;
    wire fifo_out_valid = (state == QUEUED);
    wire egress_ready;
    wire egress_full;
    wire egress_empty;
    wire output_transfer = out_valid && out_ready;
    assign pending_samples = accepted_samples - completed_samples;
    wire push = in_valid && in_ready;
    wire pop = fifo_out_valid && egress_ready;

    wire [63:0] advanced_phase = phase + in_phase_step;
    wire [ROM_AW-1:0] sine_address = advanced_phase[63 -: ROM_AW];
    wire [ROM_AW-1:0] cosine_address =
        sine_address + (TABLE_ENTRIES / 64'd4);

    process_monitor_egress #(
        .ENTRIES(EGRESS_ENTRIES)
    ) egress (
        .clk(clk),
        .request_accepted(push),
        .in_valid(fifo_out_valid),
        .in_ready(egress_ready),
        .in_sine(sine_fifo[rptr[PTR_AW-1:0]]),
        .in_cosine(cosine_fifo[rptr[PTR_AW-1:0]]),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .out_sine(out_sine),
        .out_cosine(out_cosine),
        .accepted_count(accepted_samples),
        .staged_count(staged_samples),
        .completed_count(completed_samples),
        .stored_count(egress_memory_writes),
        .blocked_cycles(egress_blocked_cycles),
        .blocked_events(egress_blocked_events),
        .level(egress_level),
        .available(egress_available),
        .full(egress_full),
        .empty(egress_empty)
    );

    wire write_wrap = push && (wptr == DEPTH - 64'd1);
    wire read_wrap = pop && (rptr == DEPTH - 64'd1);
    wire [63:0] next_wptr = push ?
        (write_wrap ? 64'd0 : wptr + 64'd1) : wptr;
    wire [63:0] next_rptr = pop ?
        (read_wrap ? 64'd0 : rptr + 64'd1) : rptr;
    wire next_wlap = wlap ^ write_wrap;
    wire next_rlap = rlap ^ read_wrap;
    wire next_empty = (next_wptr == next_rptr) &&
                      (next_wlap == next_rlap);

    always @(posedge clk) begin
        if (push) begin
            phase <= advanced_phase;
            sine_fifo[wptr[PTR_AW-1:0]] <= sine_rom[sine_address];
            cosine_fifo[wptr[PTR_AW-1:0]] <= sine_rom[cosine_address];
            // Accepted end markers close the scope; otherwise begin arms it.
            if (in_end_window)
                scope_window <= 1'b0;
            else if (in_begin_window)
                scope_window <= 1'b1;
        end

        if (output_transfer)
            retire_toggle <= !retire_toggle;

        if (push || pop) begin
            past_valid <= 1'b1;
            wptr <= next_wptr;
            rptr <= next_rptr;
            wlap <= next_wlap;
            rlap <= next_rlap;
            state <= next_empty ? EMPTY : QUEUED;
            case ({push, pop})
                2'b10: fill <= fill + 64'd1;
                2'b01: fill <= fill - 64'd1;
                default: fill <= fill;
            endcase
        end
    end

    // Rising retirement epochs check bounded occupancy inside the latched scope.
    always @(posedge clk)
        if (past_valid && scope_window && $rose(retire_toggle))
            assert (fill <= DEPTH);

    always @(posedge clk)
        if (past_valid && output_transfer)
            assert (pending_samples <= DEPTH + EGRESS_ENTRIES);
endmodule
