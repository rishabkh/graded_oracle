module audio_delivery_tap #(
    parameter integer ENTRIES = 8,
    parameter integer SERVICE_PERIOD = 4,
    parameter integer DATA_WIDTH = 64,
    parameter integer TICKET_WIDTH = 64
) (
    input  wire                         clk,
    input  wire                         enable,
    input  wire                         in_valid,
    output wire                         in_ready,
    input  wire [DATA_WIDTH-1:0]         in_data,
    output wire                         out_valid,
    output wire [DATA_WIDTH-1:0]         out_data,
    output reg  [TICKET_WIDTH-1:0]       head_ticket,
    output reg  [$clog2(ENTRIES):0]      occupancy
);
    localparam integer PTR_WIDTH = $clog2(ENTRIES);
    localparam integer PHASE_WIDTH = $clog2(SERVICE_PERIOD);
    localparam integer OCC_WIDTH = PTR_WIDTH + 1;
    localparam [OCC_WIDTH-1:0] ENTRY_LIMIT = ENTRIES;
    localparam [PTR_WIDTH-1:0] LAST_ENTRY = ENTRIES-1;
    localparam [PHASE_WIDTH-1:0] LAST_PHASE = SERVICE_PERIOD-1;
    localparam [TICKET_WIDTH-1:0] TICKET_ONE =
        {{(TICKET_WIDTH-1){1'b0}}, 1'b1};
    reg [DATA_WIDTH-1:0] samples [0:ENTRIES-1];
    reg [PTR_WIDTH-1:0] read_ptr;
    reg [PTR_WIDTH-1:0] write_ptr;
    reg [PHASE_WIDTH-1:0] phase;
    wire full = (occupancy == ENTRY_LIMIT);
    wire empty = (occupancy == {OCC_WIDTH{1'b0}});
    wire service_due = (phase == {PHASE_WIDTH{1'b0}});
    wire push = in_valid && in_ready;
    wire pop = out_valid;
    assign out_valid = enable && !empty && service_due;
    assign out_data = samples[read_ptr];
    assign in_ready = enable && (!full || pop);
    integer init_i;
    initial begin
        read_ptr = {PTR_WIDTH{1'b0}};
        write_ptr = {PTR_WIDTH{1'b0}};
        phase = {PHASE_WIDTH{1'b0}};
        head_ticket = {TICKET_WIDTH{1'b0}};
        occupancy = {OCC_WIDTH{1'b0}};
        for (init_i = 0; init_i < ENTRIES; init_i = init_i+1)
            samples[init_i] = {DATA_WIDTH{1'b0}};
    end
    always @(posedge clk) begin
        if (enable) begin
            if (empty)
                phase <= {PHASE_WIDTH{1'b0}};
            else if (phase == LAST_PHASE)
                phase <= {PHASE_WIDTH{1'b0}};
            else
                phase <= phase + 1'b1;
            if (push) begin
                samples[write_ptr] <= in_data;
                if (write_ptr == LAST_ENTRY)
                    write_ptr <= {PTR_WIDTH{1'b0}};
                else
                    write_ptr <= write_ptr + 1'b1;
            end
            if (pop) begin
                if (read_ptr == LAST_ENTRY)
                    read_ptr <= {PTR_WIDTH{1'b0}};
                else
                    read_ptr <= read_ptr + 1'b1;
                head_ticket <= head_ticket + TICKET_ONE;
            end
            case ({push, pop})
                2'b10: occupancy <= occupancy + 1'b1;
                2'b01: occupancy <= occupancy - 1'b1;
                default: occupancy <= occupancy;
            endcase
        end
    end
endmodule
module audio_gray_receipt_fifo #(
    parameter integer DEPTH = 64,
    parameter integer DATA_WIDTH = 64,
    parameter integer COUNT_WIDTH = 64,
    parameter integer TAP_DEPTH = 8,
    parameter integer TAP_PERIOD = 4
) (
    input  wire                      wr_clk,
    input  wire                      clk,
    input  wire                      i_ce,
    input  wire                      in_valid,
    output wire                      in_ready,
    input  wire [DATA_WIDTH-1:0]     in_data,
    output wire                      out_valid,
    output reg  [DATA_WIDTH-1:0]     out_data,
    input  wire                      scope_open,
    input  wire                      scope_close,
    output wire                      tap_ready,
    output wire                      tap_valid,
    output wire [DATA_WIDTH-1:0]      tap_data,
    output wire [COUNT_WIDTH-1:0]     tap_ticket,
    output wire [$clog2(TAP_DEPTH):0] tap_count
);
    // DEPTH must be a power of two, with COUNT_WIDTH > clog2(DEPTH).
    // clk is the audio playback clock; wr_clk is independent.
    // The playback interface is an always-ready sample sink: each clk edge
    // with out_valid high consumes exactly one sample.
    localparam integer ADDR_WIDTH = $clog2(DEPTH);
    localparam [COUNT_WIDTH-1:0] COUNT_ONE =
        {{(COUNT_WIDTH-1){1'b0}}, 1'b1};
    localparam [COUNT_WIDTH-1:0] DEPTH_COUNT = DEPTH;

    reg [DATA_WIDTH-1:0] sample_ram [0:DEPTH-1];

    // Wide sequence pointers wrap naturally; RAM addresses use their low bits.
    reg [COUNT_WIDTH-1:0] wbin, wgray;
    reg [COUNT_WIDTH-1:0] rbin, rgray;

    (* async_reg = "true" *) reg [COUNT_WIDTH-1:0] rgray_w1, rgray_w2;
    (* async_reg = "true" *) reg [COUNT_WIDTH-1:0] wgray_r1, wgray_r2;

    // Event-history shadows. Binary CDC shadows are verification witnesses
    // only: they never control RAM addressing, full, empty, or sample movement.
    reg [COUNT_WIDTH-1:0] last_accepted;
    reg [COUNT_WIDTH-1:0] accepted_ticket_r1, accepted_ticket_r2;
    reg [COUNT_WIDTH-1:0] last_emitted;

    reg window;
    reg receipt_valid;
    reg [COUNT_WIDTH-1:0] observed_write_ticket;
    reg [COUNT_WIDTH-1:0] prior_accept_ticket;

    function automatic [COUNT_WIDTH-1:0] gray_to_bin;
        input [COUNT_WIDTH-1:0] value;
        integer k;
        begin
            gray_to_bin[COUNT_WIDTH-1] = value[COUNT_WIDTH-1];
            for (k = COUNT_WIDTH-2; k >= 0; k = k-1)
                gray_to_bin[k] = gray_to_bin[k+1] ^ value[k];
        end
    endfunction

    wire [COUNT_WIDTH-1:0] write_used =
        wbin - gray_to_bin(rgray_w2);
    wire full = (write_used == DEPTH_COUNT);
    wire empty = (rgray == wgray_r2);

    assign in_ready = i_ce && !full;
    wire write_fire = in_valid && in_ready;
    wire playback_pending = !empty;
    wire read_fire = playback_pending && tap_ready;

    // out_data is the registered read port of the dual-port sample RAM.
    // A disabled clock-enable suppresses transfers without losing the sample.
    assign out_valid = i_ce && receipt_valid;

    wire [COUNT_WIDTH-1:0] wbin_next = wbin + COUNT_ONE;
    wire [COUNT_WIDTH-1:0] rbin_next = rbin + COUNT_ONE;
    wire [COUNT_WIDTH-1:0] visible_span =
        gray_to_bin(wgray_r2) - gray_to_bin(rgray);
    audio_delivery_tap #(
        .ENTRIES(TAP_DEPTH),
        .SERVICE_PERIOD(TAP_PERIOD),
        .DATA_WIDTH(DATA_WIDTH),
        .TICKET_WIDTH(COUNT_WIDTH)
    ) delivery_tap (
        .clk(clk),
        .enable(i_ce),
        .in_valid(playback_pending),
        .in_ready(tap_ready),
        .in_data(sample_ram[rbin[ADDR_WIDTH-1:0]]),
        .out_valid(tap_valid),
        .out_data(tap_data),
        .head_ticket(tap_ticket),
        .occupancy(tap_count)
    );

    integer init_i;
    initial begin
        wbin = {COUNT_WIDTH{1'b0}};
        wgray = {COUNT_WIDTH{1'b0}};
        rbin = {COUNT_WIDTH{1'b0}};
        rgray = {COUNT_WIDTH{1'b0}};
        rgray_w1 = {COUNT_WIDTH{1'b0}};
        rgray_w2 = {COUNT_WIDTH{1'b0}};
        wgray_r1 = {COUNT_WIDTH{1'b0}};
        wgray_r2 = {COUNT_WIDTH{1'b0}};
        last_accepted = {COUNT_WIDTH{1'b1}};
        accepted_ticket_r1 = {COUNT_WIDTH{1'b1}};
        accepted_ticket_r2 = {COUNT_WIDTH{1'b1}};
        last_emitted = {COUNT_WIDTH{1'b1}};
        window = 1'b0;
        receipt_valid = 1'b0;
        observed_write_ticket = {COUNT_WIDTH{1'b0}};
        prior_accept_ticket = {COUNT_WIDTH{1'b0}};
        out_data = {DATA_WIDTH{1'b0}};
        for (init_i = 0; init_i < DEPTH; init_i = init_i+1)
            sample_ram[init_i] = {DATA_WIDTH{1'b0}};
    end

    always @(posedge wr_clk) begin
        if (i_ce) begin
            rgray_w1 <= rgray;
            rgray_w2 <= rgray_w1;
            if (write_fire) begin
                sample_ram[wbin[ADDR_WIDTH-1:0]] <= in_data;
                last_accepted <= wbin;
                wbin <= wbin_next;
                wgray <= wbin_next ^ (wbin_next >> COUNT_ONE);
            end
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            wgray_r1 <= wgray;
            wgray_r2 <= wgray_r1;
            accepted_ticket_r1 <= last_accepted;
            accepted_ticket_r2 <= accepted_ticket_r1;

            if (scope_close)
                window <= 1'b0;
            else if (scope_open)
                window <= 1'b1;

            receipt_valid <= read_fire;
            if (read_fire) begin
                out_data <= sample_ram[rbin[ADDR_WIDTH-1:0]];
                last_emitted <= rbin;
                rbin <= rbin_next;
                rgray <= rbin_next ^ (rbin_next >> COUNT_ONE);

                // Reconstruct the visible producer's last ticket from the
                // pending span and the preceding emission's ticket. Its
                // authorization must match an earlier acceptance shadow.
                observed_write_ticket <= visible_span + last_emitted;
                prior_accept_ticket <= accepted_ticket_r2;
            end
        end
    end
    always @(posedge clk)
        if (tap_valid)
            assert ((tap_ticket + tap_count) ==
                    (last_emitted + COUNT_ONE));

    // After scope_open until scope_close, every observed delivery receipt
    // must identify the producer acceptance recorded earlier across the CDC.
    always @(posedge clk)
        if (window && receipt_valid)
            assert (observed_write_ticket == prior_accept_ticket);
endmodule
