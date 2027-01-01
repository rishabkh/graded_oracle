module texture_rr_line_store #(
    parameter integer WORD_W = 128,
    parameter integer ENTRIES = 128,
    parameter integer SETS = 4
) (
    input  wire                              clk,
    input  wire                              i_ce,
    input  wire                              i_fill,
    input  wire [$clog2(SETS)-1:0]            i_set,
    input  wire [WORD_W-1:0]                  i_word,
    input  wire                              i_read,
    input  wire [$clog2(ENTRIES)-1:0]         i_read_index,
    input  wire                              i_begin_window,
    input  wire                              i_end_window,
    output reg                               o_fill_valid,
    output reg  [$clog2(SETS)-1:0]            o_set,
    output reg  [$clog2(ENTRIES/SETS)-1:0]    o_victim_way,
    output reg  [$clog2(ENTRIES/SETS)-1:0]    o_prior_way,
    output reg  [WORD_W-1:0]                  o_word,
    output reg  [WORD_W-1:0]                  o_prior_word,
    output reg  [WORD_W-1:0]                  o_history_word,
    output reg                               o_read_valid,
    output reg  [WORD_W-1:0]                  o_read_word
);
    // Supported geometry: power-of-two SETS and WAYS, each at least two.
    localparam integer WAYS = ENTRIES / SETS;
    localparam integer SET_W = $clog2(SETS);
    localparam integer WAY_W = $clog2(WAYS);

    reg [WORD_W-1:0] line_mem [0:ENTRIES-1];
    reg [WAY_W-1:0] next_way [0:SETS-1];

    // Per-set forwarding history records the latest committed fill.
    reg [WAY_W-1:0] last_way [0:SETS-1];
    reg [WORD_W-1:0] last_word [0:SETS-1];
    reg window_active;

    initial begin
        for (integer n = 0; n < ENTRIES; n = n + 1)
            line_mem[n] = {WORD_W{1'b0}};
        for (integer s = 0; s < SETS; s = s + 1) begin
            next_way[s] = {WAY_W{1'b0}};
            last_way[s] = WAY_W'(WAYS - 1);
            last_word[s] = {WORD_W{1'b0}};
        end
        window_active = 1'b0;
        o_fill_valid = 1'b0;
        o_set = {SET_W{1'b0}};
        o_victim_way = {WAY_W{1'b0}};
        o_prior_way = {WAY_W{1'b0}};
        o_word = {WORD_W{1'b0}};
        o_prior_word = {WORD_W{1'b0}};
        o_history_word = {WORD_W{1'b0}};
        o_read_valid = 1'b0;
        o_read_word = {WORD_W{1'b0}};
    end

    // This is a fixed-latency synchronous interface, not a handshake.
    // Every enabled fill and read is accepted, including simultaneous ones.
    // Responses appear immediately after that edge and are sampled in the
    // enabled-clock domain. Disabling i_ce freezes every state register.
    always @(posedge clk) begin
        if (i_ce) begin
            o_fill_valid <= i_fill;
            o_read_valid <= i_read;

            // Q opens the observation window; R closes it and wins ties.
            if (i_end_window)
                window_active <= 1'b0;
            else if (i_begin_window)
                window_active <= 1'b1;

            if (i_read)
                o_read_word <= line_mem[i_read_index];

            if (i_fill) begin
                // Completion carries the accepted payload without requiring
                // another request or a receiver-ready signal.
                o_set <= i_set;
                o_word <= i_word;
                o_victim_way <= next_way[i_set];

                // The completion also describes the preceding fill in this
                // set: RAM supplies its payload, while forwarding history
                // supplies an independently registered copy.
                o_prior_way <= last_way[i_set];
                o_prior_word <= line_mem[{i_set, last_way[i_set]}];
                o_history_word <= last_word[i_set];

                // The genuine round-robin replacement operation.
                line_mem[{i_set, next_way[i_set]}] <= i_word;
                next_way[i_set] <= next_way[i_set] + WAY_W'(1);
                last_way[i_set] <= next_way[i_set];
                last_word[i_set] <= i_word;
            end
        end
    end

    // Reads, including completion-history reads, observe pre-write contents.
    // Within the latched scope, every completion must describe consecutive
    // replacement ways and matching RAM/forwarding-history payloads.
    always @(*) begin
        if (window_active && o_fill_valid)
            assert ((o_victim_way == WAY_W'(o_prior_way + WAY_W'(1)))
                 && (o_prior_word == o_history_word));
    end
endmodule
