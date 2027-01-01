module tile_address_issue_counter #(
    parameter integer WORD_W = 32'd64,
parameter [WORD_W-1:0] BURST_BEATS = 64'd4,
parameter integer PRESET_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  preset_valid,
    output wire                  preset_ready,
    input  wire [WORD_W-1:0]     preset_addr,
    output reg                   addr_valid,
    input  wire                  addr_ready,
    output reg  [WORD_W-1:0]     addr_data,
output reg  [WORD_W-1:0]     last_issued_addr,
output wire                  addr_last,
output wire [$clog2(PRESET_DEPTH):0] preset_queued
);
    // WORD_W >= 1 and BURST_BEATS >= 1.
    // Each accepted preset starts a fixed-length tile-address burst.
    // Address arithmetic wraps at WORD_W bits.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE  = {{(WORD_W-1){1'b0}}, 1'b1};

    reg [WORD_W-1:0] counter_gray;
    reg [WORD_W-1:0] issued_beats;
    reg [WORD_W-1:0] issued_gray_shadow;
    reg armed;
    reg past_valid;

    wire [WORD_W-1:0] next_addr = addr_data + ONE;
localparam integer PRESET_PTR_W = $clog2(PRESET_DEPTH);
localparam [PRESET_PTR_W:0] PRESET_CAP = PRESET_DEPTH;
localparam [WORD_W-1:0] LAST_BEAT = BURST_BEATS - ONE;
reg [WORD_W-1:0] preset_start [0:PRESET_DEPTH-1];
reg [WORD_W-1:0] preset_limit [0:PRESET_DEPTH-1];
reg [WORD_W-1:0] active_limit;
reg [PRESET_PTR_W:0] preset_rd, preset_wr;
wire preset_empty = (preset_rd == preset_wr);
wire preset_full = (preset_rd[PRESET_PTR_W-1:0] == preset_wr[PRESET_PTR_W-1:0]) &&
                   (preset_rd[PRESET_PTR_W] != preset_wr[PRESET_PTR_W]);
wire preset_push = preset_valid && preset_ready;
wire preset_pop = !addr_valid && !preset_empty;
wire burst_complete = addr_valid && addr_ready &&
                      (issued_beats == LAST_BEAT);
integer init_slot, queue_slot;

// Queue complete burst descriptors while the address port is occupied.
assign preset_ready = rst_n && !preset_full;
assign addr_last = addr_valid && (addr_data == active_limit);
assign preset_queued =
    (preset_rd[PRESET_PTR_W] == preset_wr[PRESET_PTR_W]) ?
    (preset_wr[PRESET_PTR_W-1:0] - preset_rd[PRESET_PTR_W-1:0]) :
    (PRESET_CAP + preset_wr[PRESET_PTR_W-1:0] - preset_rd[PRESET_PTR_W-1:0]);

    initial begin
        addr_valid         = 1'b0;
        addr_data          = ZERO;
        counter_gray       = ZERO;
        issued_beats       = ZERO;
        last_issued_addr   = ZERO;
        issued_gray_shadow = ZERO;
        armed              = 1'b0;
        past_valid         = 1'b0;
active_limit = ZERO;
preset_rd = 0;
preset_wr = 0;
for (init_slot = 0; init_slot < PRESET_DEPTH; init_slot = init_slot + 1) begin
    preset_start[init_slot] = ZERO;
    preset_limit[init_slot] = ZERO;
end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            addr_valid         <= 1'b0;
            addr_data          <= ZERO;
            counter_gray       <= ZERO;
            issued_beats       <= ZERO;
            last_issued_addr   <= ZERO;
            issued_gray_shadow <= ZERO;
            armed              <= 1'b0;
            past_valid         <= 1'b0;
active_limit <= ZERO;
preset_rd <= 0;
preset_wr <= 0;
for (queue_slot = 0; queue_slot < PRESET_DEPTH; queue_slot = queue_slot + 1) begin
    preset_start[queue_slot] <= ZERO;
    preset_limit[queue_slot] <= ZERO;
end
        end else begin
if (preset_push) begin
    preset_start[preset_wr[PRESET_PTR_W-1:0]] <= preset_addr;
    preset_limit[preset_wr[PRESET_PTR_W-1:0]] <= preset_addr + LAST_BEAT;
    if (preset_wr[PRESET_PTR_W-1:0] == PRESET_DEPTH - 1)
        preset_wr <= {~preset_wr[PRESET_PTR_W], {PRESET_PTR_W{1'b0}}};
    else
        preset_wr <= preset_wr + 1'b1;
end
if (preset_pop) begin
    if (preset_rd[PRESET_PTR_W-1:0] == PRESET_DEPTH - 1)
        preset_rd <= {~preset_rd[PRESET_PTR_W], {PRESET_PTR_W{1'b0}}};
    else
        preset_rd <= preset_rd + 1'b1;
end
if (preset_pop) begin
                // Parallel preset of the binary counter and its Gray witness.
addr_data    <= preset_start[preset_rd[PRESET_PTR_W-1:0]];
counter_gray <= preset_start[preset_rd[PRESET_PTR_W-1:0]] ^ (preset_start[preset_rd[PRESET_PTR_W-1:0]] >> ONE);
active_limit <= preset_limit[preset_rd[PRESET_PTR_W-1:0]];
                issued_beats <= ZERO;
                addr_valid   <= 1'b1;

// Q: the first activated preset arms the scope until reset.
                armed        <= 1'b1;
                past_valid   <= 1'b1;
            end else if (addr_valid && addr_ready) begin
                // Retain the address and Gray witness of the earlier transfer.
                last_issued_addr   <= addr_data;
                issued_gray_shadow <= counter_gray;

                // Normal counting, independent of subsequent preset commands.
                addr_data    <= next_addr;
                counter_gray <= next_addr ^ (next_addr >> ONE);
                issued_beats <= issued_beats + ONE;
                past_valid   <= 1'b1;

                if (issued_beats == (BURST_BEATS - ONE))
                    addr_valid <= 1'b0;
            end
            // With preset_valid=0 and addr_ready=0, every register holds.
        end
    end

    // Precedence after Q: an observed issued-address change requires a
    // corresponding change in the retained witness of an earlier transfer.
    always @(posedge clk) begin
        if (armed && past_valid && $stable(issued_gray_shadow))
            assert ($stable(last_issued_addr));
    end
always @(posedge clk) begin
    if (burst_complete)
        assert (addr_last);
end
endmodule
