module streaming_trace_cache #(
    parameter integer DEPTH = 64,
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire                  in_load_base,
    input  wire [WORD_W-1:0]     in_base_pc,
    input  wire [WORD_W-1:0]     in_start_offset,
    input  wire [WORD_W-1:0]     in_branch_flags,
    input  wire [WORD_W-1:0]     in_slot0,
    input  wire [WORD_W-1:0]     in_slot1,
    input  wire [WORD_W-1:0]     in_next_offset,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [WORD_W-1:0]     out_start_pc,
    output wire [WORD_W-1:0]     out_branch_flags,
    output wire [WORD_W-1:0]     out_slot0,
    output wire [WORD_W-1:0]     out_slot1,
    output wire [WORD_W-1:0]     out_next_pc,
    input  wire                  peer_in_valid,
    output wire                  peer_in_ready,
    input  wire [WORD_W-1:0]      peer_in_start_pc, peer_in_branch_flags,
    input  wire [WORD_W-1:0]      peer_in_slot0, peer_in_slot1, peer_in_next_pc,
    output wire                  out_peer,
    output reg  [WORD_W-1:0]      out_sequence,
    output reg  [WORD_W-1:0]      peer_alloc_seq
);
    // DEPTH is a power of two. Each entry is one two-instruction
    // dynamic trace; branch_flags[0] marks a taken edge after slot0.
    // Lines are replayed once, in insertion order, then reclaimed.
    localparam integer INDEX_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam [WORD_W-1:0] CAPACITY = DEPTH;
    localparam [WORD_W-1:0] ONE = 64'd1;
    localparam integer CHANNELS = 2, PEER_DEPTH = 6;
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
    reg [WORD_W-1:0] peer_start_mem [0:PEER_DEPTH-1], peer_next_mem [0:PEER_DEPTH-1];
    reg [WORD_W-1:0] peer_flags_mem [0:PEER_DEPTH-1];
    reg [WORD_W-1:0] peer_slot0_mem [0:PEER_DEPTH-1], peer_slot1_mem [0:PEER_DEPTH-1];
    reg [PEER_DEPTH-1:0] peer_valid;
    reg [$clog2(CHANNELS)-1:0] prefer_peer;
    reg [PEER_COUNT_W-1:0] peer_count;
    integer p;
    always @(*) begin
        peer_count = 0;
        for (p = 0; p < PEER_DEPTH; p = p + 1)
            peer_count = peer_count + peer_valid[p];
    end

    reg [WORD_W-1:0] start_pc_mem     [0:DEPTH-1];
    reg [WORD_W-1:0] branch_flags_mem [0:DEPTH-1];
    reg [WORD_W-1:0] slot0_mem        [0:DEPTH-1];
    reg [WORD_W-1:0] slot1_mem        [0:DEPTH-1];
    reg [WORD_W-1:0] next_pc_mem      [0:DEPTH-1];

    reg [WORD_W-1:0] used_lines;
    reg [WORD_W-1:0] free_slots;
    reg [WORD_W-1:0] alloc_seq;
    reg [WORD_W-1:0] retire_seq;
    reg [WORD_W-1:0] credit_end;
    reg [WORD_W-1:0] base_pc;
    reg before_first_taken;
    reg past_valid;

    wire [INDEX_W-1:0] write_index = alloc_seq[INDEX_W-1:0];
    wire [INDEX_W-1:0] read_index = retire_seq[INDEX_W-1:0];
    wire [WORD_W-1:0] incoming_base =
        in_load_base ? in_base_pc : base_pc;
    wire select_peer = peer_valid[0] && ((used_lines == 64'd0) || prefer_peer);
    assign out_peer = select_peer;
    wire peer_pop = out_valid && out_ready && select_peer;
    assign peer_in_ready = !peer_valid[PEER_DEPTH-1] || peer_pop;
    wire peer_push = peer_in_valid && peer_in_ready;

    assign in_ready = (free_slots != 64'd0);
    assign out_valid = (used_lines != 64'd0) || peer_valid[0];
    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready && !select_peer;

    assign out_start_pc = select_peer ? peer_start_mem[0] : start_pc_mem[read_index];
    assign out_branch_flags = select_peer ? peer_flags_mem[0] : branch_flags_mem[read_index];
    assign out_slot0 = select_peer ? peer_slot0_mem[0] : slot0_mem[read_index];
    assign out_slot1 = select_peer ? peer_slot1_mem[0] : slot1_mem[read_index];
    assign out_next_pc = select_peer ? peer_next_mem[0] : next_pc_mem[read_index];

    wire over_capacity = (used_lines > CAPACITY);

    integer j;
    initial begin
        used_lines = 64'd0;
        free_slots = CAPACITY;
        alloc_seq = 64'd0;
        retire_seq = 64'd0;
        credit_end = CAPACITY;
        base_pc = 64'd0;
        before_first_taken = 1'b1;
        past_valid = 1'b0;
        peer_valid = 0; prefer_peer = 0;
        out_sequence = 64'd0; peer_alloc_seq = 64'd0;
        for (j = 0; j < PEER_DEPTH; j = j + 1) begin
            peer_start_mem[j] = 64'd0; peer_next_mem[j] = 64'd0;
            peer_flags_mem[j] = 64'd0;
            peer_slot0_mem[j] = 64'd0; peer_slot1_mem[j] = 64'd0;
        end
        for (j = 0; j < DEPTH; j = j + 1) begin
            start_pc_mem[j] = 64'd0;
            branch_flags_mem[j] = 64'd0;
            slot0_mem[j] = 64'd0;
            slot1_mem[j] = 64'd0;
            next_pc_mem[j] = 64'd0;
        end
    end

    // A base-load command accompanies an accepted trace. It neither
    // consumes an extra line nor changes addresses of cached traces.
    // Each producer advances only on its own acceptance or retirement.
    always @(posedge clk) begin
        if (out_valid)
            prefer_peer <= out_ready ? !select_peer : select_peer;
        if (pop || peer_pop)
            out_sequence <= out_sequence + ONE;
        if (peer_pop) begin
            peer_valid <= peer_valid >> 1;
            for (j = 0; j < PEER_DEPTH-1; j = j + 1) begin
                peer_start_mem[j] <= peer_start_mem[j+1];
                peer_flags_mem[j] <= peer_flags_mem[j+1];
                peer_slot0_mem[j] <= peer_slot0_mem[j+1];
                peer_slot1_mem[j] <= peer_slot1_mem[j+1];
                peer_next_mem[j] <= peer_next_mem[j+1];
            end
        end
        if (peer_push) begin
            peer_alloc_seq <= peer_alloc_seq + ONE;
            peer_valid[peer_count - peer_pop] <= 1'b1;
            peer_start_mem[peer_count - peer_pop] <= peer_in_start_pc;
            peer_flags_mem[peer_count - peer_pop] <= peer_in_branch_flags;
            peer_slot0_mem[peer_count - peer_pop] <= peer_in_slot0;
            peer_slot1_mem[peer_count - peer_pop] <= peer_in_slot1;
            peer_next_mem[peer_count - peer_pop] <= peer_in_next_pc;
        end
        if (push || pop)
            past_valid <= 1'b1;

        if (push) begin
            if (in_load_base)
                base_pc <= in_base_pc;
            start_pc_mem[write_index] <= incoming_base + in_start_offset;
            branch_flags_mem[write_index] <= in_branch_flags;
            slot0_mem[write_index] <= in_slot0;
            slot1_mem[write_index] <= in_slot1;
            next_pc_mem[write_index] <= incoming_base + in_next_offset;
            alloc_seq <= alloc_seq + ONE;
        end

        if (pop) begin
            retire_seq <= retire_seq + ONE;
            credit_end <= credit_end + ONE;
            if (out_branch_flags[0])
                before_first_taken <= 1'b0;
        end

        case ({push, pop})
            2'b10: begin
                used_lines <= used_lines + ONE;
                free_slots <= free_slots - ONE;
            end
            2'b01: begin
                used_lines <= used_lines - ONE;
                free_slots <= free_slots + ONE;
            end
            default: begin
            end
        endcase
    end

    // Before the first taken-branch retirement, an unchanged mapping
    // base requires the bounded-occupancy predicate to stay false and
    // unchanged. The bound is 64, not the word's representable maximum.
    always @(posedge clk)
        if (past_valid && before_first_taken && $stable(base_pc))
            assert ($stable(over_capacity) && !over_capacity);
    always @(posedge clk)
        if (out_ready)
            assert (out_valid == ((alloc_seq + peer_alloc_seq) != out_sequence));
endmodule