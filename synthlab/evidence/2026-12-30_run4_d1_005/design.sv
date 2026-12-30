module interrupt_affinity_table #(
    parameter integer DATA_W = 64,
   parameter integer CFG_DEPTH = 8,
    parameter integer SOURCES = 6
) (
    input  wire                   clk,
    input  wire                   i_ce,
    input  wire                   cfg_valid,
    output wire                   cfg_ready,
    input  wire [1:0]             cfg_command,
    input  wire [DATA_W-1:0]      cfg_source,
    input  wire [DATA_W-1:0]      cfg_mask,
    input  wire [SOURCES-1:0]     irq_level,
    output wire [DATA_W-1:0]      cpu_irq,
   output wire [$clog2(CFG_DEPTH):0] cfg_pending,
    output wire [DATA_W-1:0]      cpu0_source_count
);
    localparam [1:0] CMD_WRITE = 2'd0;
    localparam [1:0] CMD_OPEN  = 2'd1;
    localparam [1:0] CMD_CLOSE = 2'd2;
    localparam [DATA_W-1:0] ZERO = {DATA_W{1'b0}};
    localparam [DATA_W-1:0] ONE = {{(DATA_W-1){1'b0}}, 1'b1};
    localparam [DATA_W-1:0] SOURCE_LIMIT = SOURCES;
   localparam integer CFG_AW = $clog2(CFG_DEPTH);

    // Each source may interrupt any subset of the processors.
    reg [DATA_W-1:0] affinity [0:SOURCES-1];
    reg [DATA_W-1:0] cpu0_count;
    reg window_open;
   reg [1:0] pending_command [0:CFG_DEPTH-1];
   reg [DATA_W-1:0] pending_source [0:CFG_DEPTH-1];
   reg [DATA_W-1:0] pending_mask [0:CFG_DEPTH-1];
   reg [CFG_AW:0] cfg_rd_ptr, cfg_wr_ptr;
   reg [1:0] apply_command;
   reg [DATA_W-1:0] apply_source, apply_mask;
   reg apply_changes_cpu0, apply_valid;
   wire [CFG_AW-1:0] cfg_rd_addr, cfg_wr_addr;
   wire [CFG_AW:0] cfg_queued;
   wire cfg_empty, cfg_full, cfg_load;
   integer q;

    wire [DATA_W-1:0] fanin_prefix [0:SOURCES];
    wire [DATA_W-1:0] route_prefix [0:SOURCES];
    wire [DATA_W-1:0] cpu0_fanin;

    initial begin
        cpu0_count = ZERO;
        window_open = 1'b0;
       cfg_rd_ptr = 0;
       cfg_wr_ptr = 0;
       apply_command = CMD_WRITE;
       apply_source = ZERO;
       apply_mask = ZERO;
       apply_changes_cpu0 = 1'b0;
       apply_valid = 1'b0;
       for (q = 0; q < CFG_DEPTH; q = q + 1) begin
           pending_command[q] = CMD_WRITE;
           pending_source[q] = ZERO;
           pending_mask[q] = ZERO;
       end
    end

    assign fanin_prefix[0] = ZERO;
    assign route_prefix[0] = ZERO;

    genvar g;
    generate
        for (g = 0; g < SOURCES; g = g + 1) begin : source_entry
            initial affinity[g] = ZERO;

            assign fanin_prefix[g+1] = fanin_prefix[g]
                + {{(DATA_W-1){1'b0}}, affinity[g][0]};
            assign route_prefix[g+1] = route_prefix[g]
                | (affinity[g] & {DATA_W{irq_level[g]}});
        end
    endgenerate

    assign cpu0_fanin = fanin_prefix[SOURCES];
    assign cpu_irq = route_prefix[SOURCES];
    assign cpu0_source_count = cpu0_count;
   assign cfg_rd_addr = cfg_rd_ptr[CFG_AW-1:0];
   assign cfg_wr_addr = cfg_wr_ptr[CFG_AW-1:0];
   assign cfg_queued = cfg_wr_ptr - cfg_rd_ptr;
   assign cfg_empty = (cfg_wr_ptr == cfg_rd_ptr);
   assign cfg_full = (cfg_wr_ptr == {~cfg_rd_ptr[CFG_AW],
                                   cfg_rd_ptr[CFG_AW-1:0]});
   assign cfg_load = i_ce && !apply_valid && !cfg_empty;
   assign cfg_pending = cfg_queued + apply_valid;

    // A command is accepted only on valid && ready. Disabling the
    // table applies back-pressure and freezes every state register.
   assign cfg_ready = i_ce && !cfg_full && (
        ((cfg_command == CMD_WRITE) && (cfg_source < SOURCE_LIMIT))
        || (cfg_command == CMD_OPEN)
        || (cfg_command == CMD_CLOSE)
    );
   always @(posedge clk) begin
       if (i_ce) begin
           if (cfg_valid && cfg_ready) begin
               pending_command[cfg_wr_addr] <= cfg_command;
               pending_source[cfg_wr_addr] <= cfg_source;
               pending_mask[cfg_wr_addr] <= cfg_mask;
               cfg_wr_ptr <= cfg_wr_ptr + 1'b1;
           end
           if (cfg_load) begin
               apply_command <= pending_command[cfg_rd_addr];
               apply_source <= pending_source[cfg_rd_addr];
               apply_mask <= pending_mask[cfg_rd_addr];
               apply_changes_cpu0 <= (pending_source[cfg_rd_addr] < SOURCE_LIMIT)
                   && (pending_mask[cfg_rd_addr][0] != affinity[pending_source[cfg_rd_addr]][0]);
               apply_valid <= 1'b1;
               cfg_rd_ptr <= cfg_rd_ptr + 1'b1;
           end else if (apply_valid) begin
               apply_valid <= 1'b0;
           end
       end
   end

    always @(posedge clk) begin
       if (i_ce && apply_valid) begin
           case (apply_command)
                CMD_WRITE: begin
                   affinity[apply_source] <= apply_mask;
                   if (apply_changes_cpu0) begin
                       if (apply_mask[0])
                            cpu0_count <= cpu0_count + ONE;
                        else
                            cpu0_count <= cpu0_count - ONE;
                    end
                end
                CMD_OPEN: begin
                    window_open <= 1'b1;
                end
                CMD_CLOSE: begin
                    window_open <= 1'b0;
                end
                default: begin
                end
            endcase
        end
    end

    // Between accepted OPEN and CLOSE commands, at most SOURCES
    // interrupt sources may have processor zero in their affinity.
    assert property (!window_open || (cpu0_count <= SOURCE_LIMIT));
endmodule
