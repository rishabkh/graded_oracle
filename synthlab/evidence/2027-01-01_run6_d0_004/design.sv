module fabric_semaphore_bank #(
    parameter integer WORD_W = 32,
    parameter integer CELLS = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  i_commit,
    input  wire                  i_req_valid,
    output wire                  o_req_ready,
    input  wire                  i_release,
    input  wire [WORD_W-1:0]     i_cell,
    input  wire [WORD_W-1:0]     i_requester,
    output wire                  o_rsp_valid,
    output wire                  o_rsp_success,
    output wire [WORD_W-1:0]     o_rsp_owner,
    output wire                  o_full,
    output wire                  o_empty
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] CELL_COUNT = CELLS;

    reg [CELLS-1:0] locked;
    reg [WORD_W-1:0] owner [0:CELLS-1];
    reg [WORD_W-1:0] tas_count;
    reg [WORD_W-1:0] deny_count;
    reg [WORD_W-1:0] grant_count;
    reg [WORD_W-1:0] release_count;
    reg [WORD_W-1:0] occupied_count;
    reg before_commit;

    initial begin
        locked = {CELLS{1'b0}};
        tas_count = ZERO;
        deny_count = ZERO;
        grant_count = ZERO;
        release_count = ZERO;
        occupied_count = ZERO;
        before_commit = 1'b1;
    end

    wire cell_valid;
    wire cell_locked;
    wire [WORD_W-1:0] cell_owner;
    wire take;
    wire acquire_ok;
    wire release_ok;

    assign cell_valid = (i_cell < CELL_COUNT);
    assign cell_locked = cell_valid ? locked[i_cell] : 1'b0;
    assign cell_owner = cell_valid ? owner[i_cell] : ZERO;

    // Zero-latency request/reply interface: a reply is consumed at the
    // same rising edge as its accepted request. There is no response stall.
    assign o_req_ready = i_ce && rst_n;
    assign take = i_req_valid && o_req_ready;
    assign acquire_ok = take && !i_release && cell_valid && !cell_locked;
    assign release_ok = take && i_release && cell_valid && cell_locked
                        && (cell_owner == i_requester);
    assign o_rsp_valid = take;
    assign o_rsp_success = acquire_ok || release_ok;
    assign o_rsp_owner = acquire_ok ? i_requester : cell_owner;

    // Full uses cumulative request accounting; empty reads the lock cells.
    // All event-counter arithmetic is modulo the configured word width.
    assign o_full = ((tas_count - deny_count - release_count) == CELL_COUNT);
    assign o_empty = (locked == {CELLS{1'b0}});

    wire [WORD_W-1:0] lock_sum [0:CELLS];
    wire [WORD_W-1:0] locked_count;
    assign lock_sum[0] = ZERO;
    assign locked_count = lock_sum[CELLS];

    genvar g;
    generate
        for (g = 0; g < CELLS; g = g + 1) begin : cells
            localparam [WORD_W-1:0] CELL_INDEX = g;
            assign lock_sum[g+1] = lock_sum[g]
                                + {{(WORD_W-1){1'b0}}, locked[g]};

            initial owner[g] = ZERO;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    owner[g] <= ZERO;
                end else if (i_ce) begin
                    if (acquire_ok && (i_cell == CELL_INDEX))
                        owner[g] <= i_requester;
                    else if (release_ok && (i_cell == CELL_INDEX))
                        owner[g] <= ZERO;
                end
            end
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            locked <= {CELLS{1'b0}};
            tas_count <= ZERO;
            deny_count <= ZERO;
            grant_count <= ZERO;
            release_count <= ZERO;
            occupied_count <= ZERO;
            before_commit <= 1'b1;
        end else if (i_ce) begin
            // The first configuration commit permanently ends the scope.
            if (i_commit)
                before_commit <= 1'b0;

            // Every accepted test-and-set receives success or denial,
            // including a denial for an out-of-range cell address.
            if (take && !i_release)
                tas_count <= tas_count + ONE;

            if (acquire_ok)
                grant_count <= grant_count + ONE;
            else if (take && !i_release)
                deny_count <= deny_count + ONE;

            if (release_ok)
                release_count <= release_count + ONE;

            if (acquire_ok) begin
                locked[i_cell] <= 1'b1;
                occupied_count <= occupied_count + ONE;
            end else if (release_ok) begin
                locked[i_cell] <= 1'b0;
                occupied_count <= occupied_count - ONE;
            end
        end
    end

    always @(*) begin
        if (before_commit)
            assert (!(o_full && o_empty));
    end
endmodule
