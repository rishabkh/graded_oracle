module dco_bank_integrator #(
    parameter integer CODE_BITS = 16,
    parameter integer BANKS = 4,
    parameter integer CURSOR_BITS = $clog2(BANKS + 1)
) (
    input  wire                              clk,
    input  wire                              rst_n,
    input  wire                              ce,
    input  wire                              sample_valid,
    output wire                              sample_ready,
    input  wire [CODE_BITS-1:0]              sample_count,
    input  wire                              result_ready,
    output reg                               active,
    output reg                               result_valid,
    output reg [CODE_BITS-1:0]               total,
    output reg [CURSOR_BITS-1:0]             cursor,
    output reg [BANKS*CODE_BITS-1:0]         bank_words
);
    localparam integer BANK_BITS = (CODE_BITS + BANKS - 1) / BANKS;
    localparam [CODE_BITS-1:0] BANK_MASK = {CODE_BITS{1'b1}} >> (CODE_BITS - BANK_BITS);
    reg [CODE_BITS-1:0] bank [0:BANKS-1];
    integer i;
    integer j;
    assign sample_ready = ce && !active && !result_valid;
    always @(*) begin
        for (j = 0; j < BANKS; j = j + 1) begin
            bank_words[j*CODE_BITS +: CODE_BITS] = bank[j];
        end
    end
    initial begin
        active       = 1'b0;
        result_valid = 1'b0;
        total        = {CODE_BITS{1'b0}};
        cursor       = {CURSOR_BITS{1'b0}};
        for (i = 0; i < BANKS; i = i + 1) bank[i] = {CODE_BITS{1'b0}};
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active       <= 1'b0;
            result_valid <= 1'b0;
            total        <= {CODE_BITS{1'b0}};
            cursor       <= {CURSOR_BITS{1'b0}};
            for (i = 0; i < BANKS; i = i + 1) bank[i] <= {CODE_BITS{1'b0}};
        end else if (ce) begin
            if (active) begin
                total  <= total + bank[cursor];
                cursor <= cursor + 1'b1;
                if (cursor == BANKS - 1) begin
                    active       <= 1'b0;
                    result_valid <= 1'b1;
                end
            end else if (result_valid) begin
                if (result_ready) begin
                    result_valid <= 1'b0;
                    total        <= {CODE_BITS{1'b0}};
                    cursor       <= {CURSOR_BITS{1'b0}};
                end
            end else if (sample_valid) begin
                active <= 1'b1;
                total  <= {CODE_BITS{1'b0}};
                cursor <= {CURSOR_BITS{1'b0}};
                for (i = 0; i < BANKS; i = i + 1) begin
                    bank[i] <= sample_count & (BANK_MASK << (i*BANK_BITS));
                end
            end
        end
    end
endmodule

module dco_band_sar #(
   parameter integer CODE_BITS = 16,
   parameter integer PEER_DEPTH = 7,
   parameter integer PEER_PTR_BITS = $clog2(PEER_DEPTH),
   parameter integer PEER_COUNT_BITS = $clog2(PEER_DEPTH + 1)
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
   input  wire                     peer_sample_valid,
   output wire                     peer_sample_ready,
   input  wire [CODE_BITS-1:0]     peer_sample_count,
   output reg                      peer_result_valid,
   input  wire                     peer_result_ready,
   output wire [CODE_BITS-1:0]     peer_result_count,
   output reg [PEER_COUNT_BITS-1:0] peer_queued
);
    localparam [CODE_BITS-1:0] ZERO_CODE = {CODE_BITS{1'b0}};
    localparam [CODE_BITS-1:0] ONE_CODE = {{(CODE_BITS-1){1'b0}}, 1'b1};
    localparam [CODE_BITS-1:0] TOP_BIT = {1'b1, {(CODE_BITS-1){1'b0}}};
    localparam [15:0] CODE_LIMIT = CODE_BITS;
    localparam [15:0] LAST_POSITION = CODE_LIMIT - 16'd1;
    localparam integer SENSE_BANKS = 4;
    localparam integer SENSE_CURSOR_BITS = $clog2(SENSE_BANKS + 1);
    localparam integer SENSE_BANK_BITS = (CODE_BITS + SENSE_BANKS - 1) / SENSE_BANKS;
    localparam [CODE_BITS-1:0] SENSE_MASK = {CODE_BITS{1'b1}} >> (CODE_BITS - SENSE_BANK_BITS);
   localparam integer CHANNELS = 2;
   localparam integer LANE_BITS = $clog2(CHANNELS);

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

    wire sense_active, sense_valid, sense_ready;
    wire [CODE_BITS-1:0] sense_total;
    wire [SENSE_CURSOR_BITS-1:0] sense_cursor;
    wire [SENSE_BANKS*CODE_BITS-1:0] sense_banks;

   reg [CODE_BITS-1:0] peer_words [0:PEER_DEPTH-1];
   reg [PEER_PTR_BITS-1:0] peer_read, peer_write;
   reg [LANE_BITS-1:0] owner_lane, next_lane;
   reg peer_working;
   integer peer_i;

   assign peer_sample_ready = ce && ((peer_queued < PEER_DEPTH) ||
                                    (peer_result_valid && peer_result_ready));
   assign peer_result_count = peer_words[peer_read];
   wire peer_push = peer_sample_valid && peer_sample_ready;
   wire peer_pop = ce && peer_result_valid && peer_result_ready;
   wire peer_pending = (peer_queued != 0) &&
                       !peer_working && !peer_result_valid;
   wire use_peer = !sense_active && !sense_valid && peer_pending &&
                   (!busy || (next_lane == 1'b1));
   wire use_sar = !sense_active && !sense_valid && busy &&
                  (!peer_pending || (next_lane == 1'b0));
   wire peer_complete = ce && sense_valid &&
                        (owner_lane == 1'b1) && peer_working;

   initial begin
       peer_read         = {PEER_PTR_BITS{1'b0}};
       peer_write        = {PEER_PTR_BITS{1'b0}};
       peer_queued       = {PEER_COUNT_BITS{1'b0}};
       peer_working      = 1'b0;
       peer_result_valid = 1'b0;
       owner_lane        = 1'b0;
       next_lane         = 1'b0;
       for (peer_i = 0; peer_i < PEER_DEPTH; peer_i = peer_i + 1)
           peer_words[peer_i] = ZERO_CODE;
   end

   always @(posedge clk or negedge rst_n) begin
       if (!rst_n) begin
           peer_read         <= {PEER_PTR_BITS{1'b0}};
           peer_write        <= {PEER_PTR_BITS{1'b0}};
           peer_queued       <= {PEER_COUNT_BITS{1'b0}};
           peer_working      <= 1'b0;
           peer_result_valid <= 1'b0;
           owner_lane        <= 1'b0;
           next_lane         <= 1'b0;
           for (peer_i = 0; peer_i < PEER_DEPTH; peer_i = peer_i + 1)
               peer_words[peer_i] <= ZERO_CODE;
       end else if (ce) begin
           case ({peer_push, peer_pop})
               2'b10: peer_queued <= peer_queued + 1'b1;
               2'b01: peer_queued <= peer_queued - 1'b1;
               default: begin end
           endcase
           if (peer_push) begin
               peer_words[peer_write] <= peer_sample_count;
               peer_write <= (peer_write == PEER_DEPTH - 1) ?
                             {PEER_PTR_BITS{1'b0}} : peer_write + 1'b1;
           end
           if (peer_pop) begin
               peer_result_valid <= 1'b0;
               peer_read <= (peer_read == PEER_DEPTH - 1) ?
                            {PEER_PTR_BITS{1'b0}} : peer_read + 1'b1;
           end
           if (use_sar || use_peer) begin
               owner_lane <= use_peer;
               next_lane <= use_peer ? 1'b0 : 1'b1;
           end
           if (use_peer) peer_working <= 1'b1;
           if (peer_complete) begin
               peer_words[peer_read] <= sense_total;
               peer_working         <= 1'b0;
               peer_result_valid    <= 1'b1;
           end
       end
   end

   always @(posedge clk) begin
       if (ce && peer_working && sense_valid) begin
           assert (sense_total == peer_words[peer_read]);
       end
   end

    // Acquire a complete banked window before retiring a SAR probe.
    dco_bank_integrator #(
        .CODE_BITS(CODE_BITS), .BANKS(SENSE_BANKS),
        .CURSOR_BITS(SENSE_CURSOR_BITS)
    ) measurement_unit (
        .clk(clk), .rst_n(rst_n), .ce(ce),
       .sample_valid(use_sar || use_peer), .sample_ready(sense_ready),
       .sample_count(use_peer ? peer_words[peer_read] : measured_count),
       .result_ready((owner_lane == 1'b1) ? peer_working : busy),
        .active(sense_active), .result_valid(sense_valid),
        .total(sense_total), .cursor(sense_cursor), .bank_words(sense_banks)
    );

    wire take_trial = sense_total <= reference_count;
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
               if (sense_valid && (owner_lane == 1'b0)) begin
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
endmodule
