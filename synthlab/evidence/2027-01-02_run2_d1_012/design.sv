module window_remap_sequencer #(
    parameter integer WORD_W = 8,
    parameter integer WINDOWS = 16,
    parameter integer REGIONS = 8,
    parameter integer REQUEST_DEPTH = 6
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 i_ce,

    input  wire                 scope_open_valid,
    output wire                 scope_open_ready,
    input  wire                 scope_close_valid,
    output wire                 scope_close_ready,

    input  wire                 cfg_valid,
    output wire                 cfg_ready,
    input  wire [WORD_W-1:0]    cfg_index,
    input  wire [WORD_W-1:0]    cfg_source,
    input  wire [WORD_W-1:0]    cfg_size,
    input  wire [WORD_W-1:0]    cfg_target,
    input  wire                 cfg_enable,

    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [WORD_W-1:0]    in_addr,

    output wire                 out_valid,
    input  wire                 out_ready,
    output reg  [WORD_W-1:0]    out_addr,
    output wire [REGIONS-1:0]   out_select,
    output wire [$clog2(REQUEST_DEPTH+4)-1:0] pending_requests,
    output wire                 request_integrity_fault
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] LAST_WINDOW = WINDOWS - 1;
    localparam integer REGION_BITS = $clog2(REGIONS);
    localparam [REGIONS-1:0] REGION_ONE = {{(REGIONS-1){1'b0}}, 1'b1};

    localparam integer FIFO_INDEX_W = $clog2(REQUEST_DEPTH);
    localparam integer FIFO_PTR_W = FIFO_INDEX_W + 1;
    localparam [FIFO_INDEX_W-1:0] FIFO_LAST = REQUEST_DEPTH - 1;
    localparam [FIFO_PTR_W-1:0] FIFO_CAPACITY = REQUEST_DEPTH;

    reg [WORD_W-1:0] fifo_addr [0:REQUEST_DEPTH-1];
    reg [WORD_W-1:0] fifo_ticket [0:REQUEST_DEPTH-1];
    reg fifo_parity [0:REQUEST_DEPTH-1];
    reg [FIFO_PTR_W-1:0] fifo_read_ptr;
    reg [FIFO_PTR_W-1:0] fifo_write_ptr;
    reg [FIFO_PTR_W-1:0] fifo_read_next;
    reg [FIFO_PTR_W-1:0] fifo_write_next;
    reg [WORD_W-1:0] enqueue_ticket;

    reg [WORD_W-1:0] read_addr;
    reg [WORD_W-1:0] read_ticket;
    reg read_parity;
    reg read_valid;
    reg [WORD_W-1:0] launch_addr;
    reg [WORD_W-1:0] launch_ticket;
    reg launch_parity;
    reg launch_valid;

    reg [WORD_W-1:0] window_source [0:WINDOWS-1];
    reg [WORD_W-1:0] window_size   [0:WINDOWS-1];
    reg [WORD_W-1:0] window_target [0:WINDOWS-1];
    reg              window_enable [0:WINDOWS-1];

    reg [WORD_W-1:0] request_addr;
    reg [WORD_W-1:0] mapped_addr;
    reg [WORD_W-1:0] scan_index;

    // Each stage carries the ticket of the transaction it has processed.
    reg [WORD_W-1:0] retired_ticket;
    reg [WORD_W-1:0] arm_ticket;
    reg [WORD_W-1:0] start_ticket;
    reg [WORD_W-1:0] decode_ticket;
    wire [WORD_W-1:0] next_ticket = retired_ticket + ONE;

    // History witnesses persist until the result is consumed.
    reg arm_seen;
    reg start_seen;
    reg decode_seen;
    reg finish_valid;
    reg scope_active;
    reg pv;

    wire idle = !finish_valid &&
                (arm_ticket == retired_ticket) &&
                (start_ticket == retired_ticket) &&
                (decode_ticket == retired_ticket);

    wire [FIFO_INDEX_W-1:0] fifo_read_index =
        fifo_read_ptr[FIFO_INDEX_W-1:0];
    wire [FIFO_INDEX_W-1:0] fifo_write_index =
        fifo_write_ptr[FIFO_INDEX_W-1:0];
    wire fifo_empty = fifo_read_ptr == fifo_write_ptr;
    wire fifo_full =
        (fifo_read_ptr[FIFO_INDEX_W] != fifo_write_ptr[FIFO_INDEX_W]) &&
        (fifo_read_index == fifo_write_index);
    wire [FIFO_PTR_W-1:0] fifo_used =
        (fifo_read_ptr[FIFO_INDEX_W] == fifo_write_ptr[FIFO_INDEX_W]) ?
        ({1'b0, fifo_write_index} - {1'b0, fifo_read_index}) :
        (FIFO_CAPACITY - {1'b0, fifo_read_index} +
         {1'b0, fifo_write_index});
    wire buffered_empty = fifo_empty && !read_valid && !launch_valid;
    wire launch_fire = i_ce && scope_active && idle && launch_valid;
    wire launch_ready = !launch_valid || launch_fire;
    wire read_fire = i_ce && read_valid && launch_ready;
    wire read_ready = !read_valid || read_fire;
    wire fifo_pop = i_ce && !fifo_empty && read_ready;
    wire fifo_push = in_valid && in_ready;

    assign pending_requests =
        fifo_used + read_valid + launch_valid + !idle;
    assign request_integrity_fault =
        launch_valid && (launch_parity != (^launch_addr));

    always @(*) begin
        fifo_read_next = fifo_read_ptr;
        if (fifo_read_index == FIFO_LAST) begin
            fifo_read_next[FIFO_INDEX_W-1:0] = {FIFO_INDEX_W{1'b0}};
            fifo_read_next[FIFO_INDEX_W] = !fifo_read_ptr[FIFO_INDEX_W];
        end else begin
            fifo_read_next = fifo_read_ptr + 1'b1;
        end
        fifo_write_next = fifo_write_ptr;
        if (fifo_write_index == FIFO_LAST) begin
            fifo_write_next[FIFO_INDEX_W-1:0] = {FIFO_INDEX_W{1'b0}};
            fifo_write_next[FIFO_INDEX_W] = !fifo_write_ptr[FIFO_INDEX_W];
        end else begin
            fifo_write_next = fifo_write_ptr + 1'b1;
        end
    end

    assign scope_open_ready =
        i_ce && !scope_active && idle && buffered_empty;
    assign scope_close_ready =
        i_ce && scope_active && idle && buffered_empty;
    assign cfg_ready = i_ce && !scope_active && idle && buffered_empty &&
                       !scope_open_valid && (cfg_index < WINDOWS);
    assign in_ready = i_ce && scope_active && !scope_close_valid &&
                      (!fifo_full || fifo_pop);

    // Both sides of the transaction interface are enable-qualified.
    // In particular, a disabled cycle cannot consume a held result.
    assign out_valid = i_ce && finish_valid;
    assign out_select = decode_seen ?
        (REGION_ONE << out_addr[WORD_W-1 -: REGION_BITS]) :
        {REGIONS{1'b0}};

    wire [WORD_W-1:0] scan_offset =
        request_addr - window_source[scan_index];
    wire scan_hit = window_enable[scan_index] &&
                    (request_addr >= window_source[scan_index]) &&
                    (scan_offset < window_size[scan_index]);
    wire [WORD_W-1:0] translated_addr =
        window_target[scan_index] + scan_offset;

    integer q;
    initial begin
        fifo_read_ptr = {FIFO_PTR_W{1'b0}};
        fifo_write_ptr = {FIFO_PTR_W{1'b0}};
        enqueue_ticket = ZERO;
        read_addr = ZERO;
        read_ticket = ZERO;
        read_parity = 1'b0;
        read_valid = 1'b0;
        launch_addr = ZERO;
        launch_ticket = ZERO;
        launch_parity = 1'b0;
        launch_valid = 1'b0;
        for (q = 0; q < REQUEST_DEPTH; q = q + 1) begin
            fifo_addr[q] = ZERO;
            fifo_ticket[q] = ZERO;
            fifo_parity[q] = 1'b0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fifo_read_ptr <= {FIFO_PTR_W{1'b0}};
            fifo_write_ptr <= {FIFO_PTR_W{1'b0}};
            enqueue_ticket <= ZERO;
            read_addr <= ZERO;
            read_ticket <= ZERO;
            read_parity <= 1'b0;
            read_valid <= 1'b0;
            launch_addr <= ZERO;
            launch_ticket <= ZERO;
            launch_parity <= 1'b0;
            launch_valid <= 1'b0;
            for (q = 0; q < REQUEST_DEPTH; q = q + 1) begin
                fifo_addr[q] <= ZERO;
                fifo_ticket[q] <= ZERO;
                fifo_parity[q] <= 1'b0;
            end
        end else if (i_ce) begin
            if (fifo_push) begin
                fifo_addr[fifo_write_index] <= in_addr;
                fifo_ticket[fifo_write_index] <= enqueue_ticket + ONE;
                fifo_parity[fifo_write_index] <= ^in_addr;
                fifo_write_ptr <= fifo_write_next;
                enqueue_ticket <= enqueue_ticket + ONE;
            end
            if (fifo_pop)
                fifo_read_ptr <= fifo_read_next;

            // The synchronous memory read can stall independently of launch.
            if (read_ready) begin
                read_valid <= !fifo_empty;
                if (!fifo_empty) begin
                    read_addr <= fifo_addr[fifo_read_index];
                    read_ticket <= fifo_ticket[fifo_read_index];
                    read_parity <= fifo_parity[fifo_read_index];
                end
            end

            // Isolate the memory read path from the window scanner.
            if (launch_ready) begin
                launch_valid <= read_valid;
                if (read_valid) begin
                    launch_addr <= read_addr;
                    launch_ticket <= read_ticket;
                    launch_parity <= read_parity;
                end
            end
        end
    end

    always @(posedge clk)
        if (pv && launch_fire)
            assert ((launch_ticket == next_ticket) && !request_integrity_fault);

    integer k;
    initial begin
        request_addr = ZERO;
        mapped_addr = ZERO;
        out_addr = ZERO;
        scan_index = ZERO;
        retired_ticket = ZERO;
        arm_ticket = ZERO;
        start_ticket = ZERO;
        decode_ticket = ZERO;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        decode_seen = 1'b0;
        finish_valid = 1'b0;
        scope_active = 1'b0;
        pv = 1'b0;
        for (k = 0; k < WINDOWS; k = k + 1) begin
            window_source[k] = ZERO;
            window_size[k] = ZERO;
            window_target[k] = ZERO;
            window_enable[k] = 1'b0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            request_addr <= ZERO;
            mapped_addr <= ZERO;
            out_addr <= ZERO;
            scan_index <= ZERO;
            retired_ticket <= ZERO;
            arm_ticket <= ZERO;
            start_ticket <= ZERO;
            decode_ticket <= ZERO;
            arm_seen <= 1'b0;
            start_seen <= 1'b0;
            decode_seen <= 1'b0;
            finish_valid <= 1'b0;
            scope_active <= 1'b0;
            pv <= 1'b0;
            for (k = 0; k < WINDOWS; k = k + 1) begin
                window_source[k] <= ZERO;
                window_size[k] <= ZERO;
                window_target[k] <= ZERO;
                window_enable[k] <= 1'b0;
            end
        end else if (i_ce) begin
            pv <= 1'b1;

            // Q opens a session; R closes it only between transactions.
            if (scope_open_valid && scope_open_ready)
                scope_active <= 1'b1;
            else if (scope_close_valid && scope_close_ready)
                scope_active <= 1'b0;

            if (cfg_valid && cfg_ready) begin
                window_source[cfg_index] <= cfg_source;
                window_size[cfg_index] <= cfg_size;
                window_target[cfg_index] <= cfg_target;
                window_enable[cfg_index] <= cfg_enable;
            end

            if (finish_valid) begin
                if (out_ready) begin
                    // Retire exactly one result and realign empty stages.
                    retired_ticket <= next_ticket;
                    arm_ticket <= next_ticket;
                    start_ticket <= next_ticket;
                    decode_ticket <= next_ticket;
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    decode_seen <= 1'b0;
                    finish_valid <= 1'b0;
                    scan_index <= ZERO;
                end
            end else if (decode_ticket != retired_ticket) begin
                // FINISH: publication never waits for out_ready.
                finish_valid <= 1'b1;
            end else if (start_ticket != retired_ticket) begin
                // Capture the rewritten address before region decoding.
                out_addr <= mapped_addr;
                decode_ticket <= start_ticket;
                decode_seen <= 1'b1;
            end else if (arm_ticket != retired_ticket) begin
                // Lowest numbered matching window wins. A complete miss
                // preserves the original address.
                if (scan_hit) begin
                    mapped_addr <= translated_addr;
                    start_ticket <= arm_ticket;
                    start_seen <= 1'b1;
                    decode_ticket <= retired_ticket;
                    decode_seen <= 1'b0;
                end else if (scan_index == LAST_WINDOW) begin
                    start_ticket <= arm_ticket;
                    start_seen <= 1'b1;
                    decode_ticket <= retired_ticket;
                    decode_seen <= 1'b0;
                end else begin
                    scan_index <= scan_index + ONE;
                end
            end else if (launch_fire) begin
                // ARM: dispatch the oldest admitted request.
                request_addr <= launch_addr;
                mapped_addr <= launch_addr;
                scan_index <= ZERO;
                arm_ticket <= launch_ticket;
                arm_seen <= 1'b1;
                start_ticket <= retired_ticket;
                start_seen <= 1'b0;
                decode_ticket <= retired_ticket;
                decode_seen <= 1'b0;
            end
        end
    end

    // Within an open session, a finish edge requires both earlier steps.
    always @(posedge clk)
        if (pv && scope_active && $rose(finish_valid))
            assert (arm_seen && start_seen);
endmodule
