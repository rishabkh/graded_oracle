module feature_parity_deadline #(
    parameter integer DATA_W = 64,
    parameter integer COUNT_W = 64,
    parameter [COUNT_W-1:0] RESPONSE_CYCLES = 64'd4,
    parameter integer CACHE_DEPTH = 5
) (
    input  wire                   clk,
    input  wire                   scope_open,
    input  wire                   scope_close,
    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [DATA_W-1:0]      in_data,
    output reg                    out_valid,
    input  wire                   out_ready,
    output wire [DATA_W-1:0]      out_data,
    output wire                   out_parity,
    output wire [COUNT_W-1:0]     out_deadline_stamp,
    output reg                    cache_used,
    output wire [CACHE_DEPTH-1:0] cache_resident
);
    // Supported parameters: DATA_W is divisible by four, COUNT_W >= 3,
    // and RESPONSE_CYCLES >= 4. Only one feature word is accepted at a time.
    localparam [COUNT_W-1:0] C0 = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] C1 = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] C2 = C1 + C1;
    localparam [COUNT_W-1:0] C3 = C2 + C1;
    localparam integer CACHE_PTR_W = $clog2(CACHE_DEPTH);
    localparam [CACHE_PTR_W-1:0] CACHE_LAST = CACHE_DEPTH - 1;

    reg [DATA_W-1:0] word_q;
    reg [DATA_W-1:0] pair_q;
    reg [DATA_W-1:0] quad_q;
    reg              parity_q;
    reg [COUNT_W-1:0] phase;
    reg [COUNT_W-1:0] ticks_left;
    reg [COUNT_W-1:0] deadline_events;
    reg pending;
    reg window;
    reg past_valid;
    reg [DATA_W-1:0] cache_tag [0:CACHE_DEPTH-1];
    reg [DATA_W-1:0] cache_pair [0:CACHE_DEPTH-1];
    reg [CACHE_DEPTH-1:0] cache_valid;
    reg [CACHE_DEPTH-1:0] cache_recent;
    reg [CACHE_PTR_W-1:0] cache_replace;
    reg [CACHE_PTR_W-1:0] cache_slot;
    reg cache_lookup_hit;
    reg [CACHE_PTR_W-1:0] cache_lookup_slot;
    reg cache_victim_found;
    reg [CACHE_PTR_W-1:0] cache_victim;
    integer cache_lookup_i;
    integer cache_victim_i;
    integer cache_scan;
    integer cache_init_i;

    // Registered XOR tree: 64 -> 32 -> 16 -> 1 at default width.
    // Partial words retain the data-word width, with unused bits zeroed.
    wire [DATA_W-1:0] pair_from_word;
    wire [DATA_W-1:0] quad_from_pairs;
    assign pair_from_word = {
        {(DATA_W/2){1'b0}},
        (word_q[DATA_W-1:DATA_W/2] ^ word_q[DATA_W/2-1:0])
    };
    assign quad_from_pairs = {
        {(DATA_W-DATA_W/4){1'b0}},
        (pair_q[DATA_W/2-1:DATA_W/4] ^ pair_q[DATA_W/4-1:0])
    };

    assign in_ready = !pending && !out_valid;
    assign out_data = word_q;
    assign out_parity = parity_q;
    assign out_deadline_stamp = deadline_events;

    wire accept = in_valid && in_ready;
    wire retire = out_valid && out_ready;
    wire service = pending && (!out_valid || out_ready);
    wire cache_write = service && (phase == C0);
    wire [CACHE_PTR_W-1:0] cache_write_slot = cache_used ? cache_slot : cache_victim;
    wire [DATA_W-1:0] cached_quad;
    assign cache_resident = cache_valid;
    assign cached_quad = {
        {(DATA_W-DATA_W/4){1'b0}},
        (cache_pair[cache_slot][DATA_W/2-1:DATA_W/4] ^
         cache_pair[cache_slot][DATA_W/4-1:0])
    };
    always @(*) begin
        cache_lookup_hit = 1'b0;
        cache_lookup_slot = {CACHE_PTR_W{1'b0}};
        for (cache_lookup_i = 0; cache_lookup_i < CACHE_DEPTH; cache_lookup_i = cache_lookup_i + 1) begin
            if (!cache_lookup_hit && cache_valid[cache_lookup_i] &&
                (cache_tag[cache_lookup_i] == in_data)) begin
                cache_lookup_hit = 1'b1;
                cache_lookup_slot = cache_lookup_i[CACHE_PTR_W-1:0];
            end
        end
    end
    always @(*) begin
        cache_victim = cache_replace;
        cache_victim_found = 1'b0;
        cache_scan = 0;
        for (cache_victim_i = 0; cache_victim_i < CACHE_DEPTH; cache_victim_i = cache_victim_i + 1) begin
            cache_scan = cache_replace + cache_victim_i;
            if (cache_scan >= CACHE_DEPTH)
                cache_scan = cache_scan - CACHE_DEPTH;
            if (!cache_victim_found &&
                (!cache_valid[cache_scan] || !cache_recent[cache_scan])) begin
                cache_victim = cache_scan[CACHE_PTR_W-1:0];
                cache_victim_found = 1'b1;
            end
        end
    end

    initial begin
        word_q = {DATA_W{1'b0}};
        pair_q = {DATA_W{1'b0}};
        quad_q = {DATA_W{1'b0}};
        parity_q = 1'b0;
        phase = C0;
        ticks_left = C0;
        deadline_events = C0;
        pending = 1'b0;
        out_valid = 1'b0;
        window = 1'b0;
        past_valid = 1'b0;
        cache_used = 1'b0;
        cache_valid = {CACHE_DEPTH{1'b0}};
        cache_recent = {CACHE_DEPTH{1'b0}};
        cache_replace = {CACHE_PTR_W{1'b0}};
        cache_slot = {CACHE_PTR_W{1'b0}};
        for (cache_init_i = 0; cache_init_i < CACHE_DEPTH; cache_init_i = cache_init_i + 1) begin
            cache_tag[cache_init_i] = {DATA_W{1'b0}};
            cache_pair[cache_init_i] = {DATA_W{1'b0}};
        end
    end
    always @(posedge clk) begin
        if (accept && cache_lookup_hit)
            cache_recent[cache_lookup_slot] <= 1'b1;
        if (cache_write) begin
            cache_valid[cache_write_slot] <= 1'b1;
            cache_tag[cache_write_slot] <= word_q;
            cache_pair[cache_write_slot] <= pair_from_word;
            if (!cache_used) begin
                if (!cache_victim_found)
                    cache_recent <= {CACHE_DEPTH{1'b0}};
                cache_recent[cache_victim] <= 1'b1;
                if (cache_victim == CACHE_LAST)
                    cache_replace <= {CACHE_PTR_W{1'b0}};
                else
                    cache_replace <= cache_victim + 1'b1;
            end
        end
    end

    always @(posedge clk) begin
        // Latched between-scope window; closing has priority.
        if (scope_close)
            window <= 1'b0;
        else if (scope_open)
            window <= 1'b1;

        if (accept || retire || service || scope_open || scope_close)
            past_valid <= 1'b1;

        if (retire)
            out_valid <= 1'b0;

        if (accept) begin
            cache_used <= cache_lookup_hit;
            cache_slot <= cache_lookup_slot;
            word_q <= in_data;
            pending <= 1'b1;
            phase <= C0;
            ticks_left <= RESPONSE_CYCLES;
        end else if (service) begin
            if (ticks_left != C0)
                ticks_left <= ticks_left - C1;

            // A deadline rollover is recorded even if validation fails.
            if (ticks_left == C1)
                deadline_events <= deadline_events + C1;

            if (phase == C0) begin
                if (cache_used) begin
                    pair_q <= cache_pair[cache_slot];
                    quad_q <= cached_quad;
                    parity_q <= ^cached_quad;
                    phase <= C3;
                    ticks_left <= ticks_left - C3;
                end else begin
                pair_q <= pair_from_word;
                phase <= C1;
                end
            end else if (phase == C1) begin
                quad_q <= quad_from_pairs;
                phase <= C2;
            end else if (phase == C2) begin
                parity_q <= ^quad_q;
                phase <= C3;
            end else if (phase == RESPONSE_CYCLES - C1) begin
                // End-to-end parity validation qualifies publication.
                if (parity_q == (^word_q)) begin
                    pending <= 1'b0;
                    out_valid <= 1'b1;
                    ticks_left <= C0;
                    phase <= C0;
                end
            end else begin
                phase <= phase + C1;
            end
        end
    end

    // An outstanding request must not survive a deadline rollover.
    // Successful completion changes pending, exempting that transition.
    always @(posedge clk)
        if (past_valid && window && pending && $stable(pending))
            assert ($stable(deadline_events));
    always @(posedge clk)
        if (past_valid && service && cache_used && (phase == C0))
            assert ((^cache_pair[cache_slot]) == (^word_q));
endmodule
