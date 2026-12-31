module filtered_event_registry #(
    parameter integer ENTRIES = 8,
    parameter integer KEY_W = 64
) (
    input  wire                 clk,
    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [KEY_W-1:0]     in_key,
    input  wire                 in_begin,
    input  wire                 in_end,
    output wire                 out_valid,
    input  wire                 out_ready,
    output wire                 out_hit,
    output wire [KEY_W-1:0]     out_key
);
    localparam [63:0] ENTRY_COUNT = ENTRIES;

    reg [KEY_W-1:0] key_mem [0:ENTRIES-1];
    reg [63:0] sig_mem [0:ENTRIES-1];
    reg [ENTRIES-1:0] entry_valid;
    reg [63:0] write_slot;
    reg [63:0] active_slot;
    reg pending;
    reg [KEY_W-1:0] query_key;

    // Acceptance history, carried into the retirement audit record.
    reg [KEY_W-1:0] accepted_key;
    reg retired_valid;
    reg retired_hit;
    reg [KEY_W-1:0] retired_key;
    reg [KEY_W-1:0] retired_prior;
    reg window_open;

    // Four interleaved parity lanes form a small precomputed filter.
    // Signatures use a 64-bit container, like the registry's counters.
    function automatic [63:0] signature64;
        input [KEY_W-1:0] value;
        integer b;
        begin
            signature64 = 64'd0;
            for (b = 0; b < KEY_W; b = b + 1)
                signature64[b % 4] = signature64[b % 4] ^ value[b];
        end
    endfunction

    wire [63:0] query_signature;
    assign query_signature = signature64(query_key);

    reg match_found;
    reg [KEY_W-1:0] match_key;
    integer scan;
    always @(*) begin
        match_found = 1'b0;
        match_key = {KEY_W{1'b0}};
        for (scan = 0; scan < ENTRIES; scan = scan + 1) begin
            if (entry_valid[scan] &&
                sig_mem[scan] == query_signature) begin
                // Only signature candidates reach the full-key compare.
                if (!match_found && key_mem[scan] == query_key) begin
                    match_found = 1'b1;
                    match_key = key_mem[scan];
                end
            end
        end
    end

    assign in_ready = !pending;
    assign out_valid = pending;
    assign out_hit = pending && match_found;
    assign out_key = match_key;

    wire take_input;
    wire take_output;
    assign take_input = in_valid && in_ready;
    assign take_output = out_valid && out_ready;

    integer init_index;
    initial begin
        entry_valid = {ENTRIES{1'b0}};
        write_slot = 64'd0;
        active_slot = 64'd0;
        pending = 1'b0;
        query_key = {KEY_W{1'b0}};
        accepted_key = {KEY_W{1'b0}};
        retired_valid = 1'b0;
        retired_hit = 1'b0;
        retired_key = {KEY_W{1'b0}};
        retired_prior = {KEY_W{1'b0}};
        window_open = 1'b0;
        for (init_index = 0; init_index < ENTRIES; init_index = init_index + 1) begin
            key_mem[init_index] = {KEY_W{1'b0}};
            sig_mem[init_index] = 64'd0;
        end
    end

    always @(posedge clk) begin
        if (take_input) begin
            // Round-robin replacement is intentional registry eviction.
            // No new command is accepted until its predecessor responds.
            key_mem[write_slot] <= in_key;
            sig_mem[write_slot] <= signature64(in_key);
            entry_valid[write_slot] <= 1'b1;
            active_slot <= write_slot;
            query_key <= in_key;
            accepted_key <= in_key;
            pending <= 1'b1;
            retired_valid <= 1'b0;

            if (write_slot == ENTRY_COUNT - 64'd1)
                write_slot <= 64'd0;
            else
                write_slot <= write_slot + 64'd1;

            // Q and R are accepted per-command scope markers.
            // An end marker wins if both markers accompany one command.
            if (in_end)
                window_open <= 1'b0;
            else if (in_begin)
                window_open <= 1'b1;
        end

        if (take_output) begin
            pending <= 1'b0;
            retired_valid <= 1'b1;
            retired_hit <= match_found;
            retired_key <= match_key;
            retired_prior <= accepted_key;
        end
    end

    // Between accepted begin/end markers, a retired registration response
    // must report a match to the key recorded at its earlier acceptance.
    always @(posedge clk)
        if (window_open && retired_valid)
            assert (retired_hit && retired_key == retired_prior);
endmodule
