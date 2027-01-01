module scoped_chien_root_buffer #(
    parameter integer DATA_W = 128,
    parameter integer DEPTH = 16,
    parameter integer SCAN_POINTS = DEPTH
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_cmd_valid,
    output wire                  o_cmd_ready,
    input  wire [DATA_W-1:0]     i_c0,
    input  wire [DATA_W-1:0]     i_c1,
    input  wire [DATA_W-1:0]     i_c2,
    input  wire                  i_begin_window,
    input  wire                  i_end_window,
    output wire                  o_busy,
    output wire                  o_valid,
    input  wire                  i_out_ready,
    output wire [DATA_W-1:0]     o_position,
    output wire                  o_done_valid,
    input  wire                  i_done_ready
);
    // Supported configurations: DATA_W = 128, power-of-two DEPTH
    // between 2 and 16, and SCAN_POINTS between 1 and 16.
    // Each command scans only the configured finite position window.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam integer PTR_W = ADDR_W + 1;
    localparam integer POS_W = (SCAN_POINTS <= 1) ? 1 : $clog2(SCAN_POINTS);
    localparam [PTR_W-1:0] DEPTH_LIMIT = PTR_W'(DEPTH);
    localparam [ADDR_W-1:0] BANK_LIMIT = ADDR_W'(DEPTH / 2);
    localparam [POS_W-1:0] LAST_POSITION = POS_W'(SCAN_POINTS - 1);
    localparam [DATA_W-1:0] REDUCTION =
        DATA_W'(128'h00000000000000000000000000000087);

    // GF(2^128), reduced by x^128 + x^7 + x^2 + x + 1.
    function automatic [DATA_W-1:0] gf_xtime;
        input [DATA_W-1:0] v;
        begin
            gf_xtime = (v << 1)
                     ^ (v[DATA_W-1] ? REDUCTION : {DATA_W{1'b0}});
        end
    endfunction

    reg scan_active;
    reg zero_phase;
    reg [POS_W-1:0] position;
    reg [DATA_W-1:0] c0;
    reg [DATA_W-1:0] linear_term;
    reg [DATA_W-1:0] quadratic_term;
    reg done_pending;
    reg window_active;

    // A discovered root reserves an address before its position commits.
    reg pending_hit;
    reg [POS_W-1:0] pending_position;
    reg [POS_W-1:0] root_positions [0:DEPTH-1];
    reg [PTR_W-1:0] alloc_ptr;
    reg [PTR_W-1:0] commit_ptr;
    reg [PTR_W-1:0] read_ptr;
    reg [PTR_W-1:0] stored_count;
    reg [ADDR_W-1:0] bank0_count;
    reg [ADDR_W-1:0] bank1_count;

    wire [PTR_W-1:0] pending_count =
        {{(PTR_W-1){1'b0}}, pending_hit};
    wire [PTR_W-1:0] allocated_distance = alloc_ptr - read_ptr;
    wire [PTR_W-1:0] committed_distance = commit_ptr - read_ptr;

    // Even and odd ticket counts, including the pending reservation.
    wire [ADDR_W-1:0] bank0_distance =
        (alloc_ptr[PTR_W-1:1] + ADDR_W'(alloc_ptr[0]))
      - (read_ptr[PTR_W-1:1] + ADDR_W'(read_ptr[0]));
    wire [ADDR_W-1:0] bank1_distance =
        alloc_ptr[PTR_W-1:1] - read_ptr[PTR_W-1:1];

    wire [DATA_W-1:0] evaluation = zero_phase
        ? c0 : (c0 ^ linear_term ^ quadratic_term);
    wire evaluation_hit = (evaluation == {DATA_W{1'b0}});

    // Every interface transfer is qualified by the global clock enable.
    // Root validity depends only on committed data, never receiver ready.
    assign o_valid = i_ce && (stored_count != PTR_W'(0));
    assign o_position = DATA_W'(root_positions[read_ptr[ADDR_W-1:0]]);
    wire pop = o_valid && i_out_ready;

    wire space_for_root = (allocated_distance < DEPTH_LIMIT) || pop;
    wire reserve_hit = i_ce && scan_active
                     && evaluation_hit && space_for_root;
    wire advance_search = i_ce && scan_active
                        && (!evaluation_hit || space_for_root);

    // Completion is independent of root draining and both ready inputs.
    // Waiting for the final pending write ensures all roots are committed
    // before completion is offered.
    assign o_done_valid = i_ce && done_pending && !pending_hit;

    // Commands are serialized. A refused command remains unaccepted until
    // ready is asserted; no command can overwrite a scan or queued roots.
    assign o_cmd_ready = i_ce && !scan_active && !done_pending
                       && !pending_hit
                       && (allocated_distance == PTR_W'(0));
    assign o_busy = scan_active || done_pending || pending_hit
                  || (allocated_distance != PTR_W'(0));

    wire bank0_allocate = reserve_hit && !alloc_ptr[0];
    wire bank1_allocate = reserve_hit &&  alloc_ptr[0];
    wire bank0_retire = pop && !read_ptr[0];
    wire bank1_retire = pop &&  read_ptr[0];

    initial begin
        scan_active = 1'b0;
        zero_phase = 1'b0;
        position = {POS_W{1'b0}};
        c0 = {DATA_W{1'b0}};
        linear_term = {DATA_W{1'b0}};
        quadratic_term = {DATA_W{1'b0}};
        done_pending = 1'b0;
        window_active = 1'b0;
        pending_hit = 1'b0;
        pending_position = {POS_W{1'b0}};
        alloc_ptr = {PTR_W{1'b0}};
        commit_ptr = {PTR_W{1'b0}};
        read_ptr = {PTR_W{1'b0}};
        stored_count = {PTR_W{1'b0}};
        bank0_count = {ADDR_W{1'b0}};
        bank1_count = {ADDR_W{1'b0}};
        for (integer n = 0; n < DEPTH; n = n + 1)
            root_positions[n] = {POS_W{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_end_window)
                window_active <= 1'b0;
            else if (i_begin_window)
                window_active <= 1'b1;

            // Pending data commits even if the scanner is idle, the
            // receiver is not ready, or no further command is offered.
            if (pending_hit) begin
                root_positions[commit_ptr[ADDR_W-1:0]] <= pending_position;
                commit_ptr <= commit_ptr + PTR_W'(1);
            end
            if (pop)
                read_ptr <= read_ptr + PTR_W'(1);

            case ({pending_hit, pop})
                2'b10: stored_count <= stored_count + PTR_W'(1);
                2'b01: stored_count <= stored_count - PTR_W'(1);
                default: stored_count <= stored_count;
            endcase

            pending_hit <= reserve_hit;
            if (reserve_hit) begin
                pending_position <= position;
                alloc_ptr <= alloc_ptr + PTR_W'(1);
            end

            case ({bank0_allocate, bank0_retire})
                2'b10: bank0_count <= bank0_count + ADDR_W'(1);
                2'b01: bank0_count <= bank0_count - ADDR_W'(1);
                default: bank0_count <= bank0_count;
            endcase
            case ({bank1_allocate, bank1_retire})
                2'b10: bank1_count <= bank1_count + ADDR_W'(1);
                2'b01: bank1_count <= bank1_count - ADDR_W'(1);
                default: bank1_count <= bank1_count;
            endcase

            if (o_done_valid && i_done_ready)
                done_pending <= 1'b0;

            if (i_cmd_valid && o_cmd_ready) begin
                scan_active <= 1'b1;
                zero_phase <= 1'b1;
                position <= {POS_W{1'b0}};
                c0 <= i_c0;
                linear_term <= i_c1;
                quadratic_term <= i_c2;
            end

            // Evaluate c0 + c1*x + c2*x^2 over SCAN_POINTS positions.
            // Position 0 denotes x=0; positions 1,2,... denote
            // x=1,alpha,... . A full result queue stalls a hit without
            // losing it. Non-hits advance without any receiver input.
            if (advance_search) begin
                if (position == LAST_POSITION) begin
                    scan_active <= 1'b0;
                    done_pending <= 1'b1;
                end else if (zero_phase) begin
                    zero_phase <= 1'b0;
                    position <= POS_W'(1);
                end else begin
                    position <= position + POS_W'(1);
                    linear_term <= gf_xtime(linear_term);
                    quadratic_term <= gf_xtime(gf_xtime(quadratic_term));
                end
            end
        end
    end

    always @(posedge clk) begin
        if (window_active)
            assert ((bank0_count <= BANK_LIMIT)
                 && (bank1_count <= BANK_LIMIT));
    end
endmodule
