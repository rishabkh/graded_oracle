module audio_gray_receipt_fifo #(
    parameter integer DEPTH = 64,
    parameter integer DATA_WIDTH = 64,
    parameter integer COUNT_WIDTH = 64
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
    input  wire                      scope_close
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
    wire read_fire = i_ce && !empty;

    // out_data is the registered read port of the dual-port sample RAM.
    // A disabled clock-enable suppresses transfers without losing the sample.
    assign out_valid = i_ce && receipt_valid;

    wire [COUNT_WIDTH-1:0] wbin_next = wbin + COUNT_ONE;
    wire [COUNT_WIDTH-1:0] rbin_next = rbin + COUNT_ONE;
    wire [COUNT_WIDTH-1:0] visible_span =
        gray_to_bin(wgray_r2) - gray_to_bin(rgray);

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

    // After scope_open until scope_close, every observed delivery receipt
    // must identify the producer acceptance recorded earlier across the CDC.
    always @(posedge clk)
        if (window && receipt_valid)
            assert (observed_write_ticket == prior_accept_ticket);
endmodule
