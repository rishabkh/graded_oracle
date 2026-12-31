module viewport_stack_accounting #(
    parameter [7:0] STACK_DEPTH = 8'd48
) (
    input  wire       clk,
    input  wire       i_ce,
    input  wire [1:0] cmd,
    input  wire       window_open,
    input  wire       window_close,
    output reg  [7:0] stack_ptr,
    output reg  [7:0] high_water,
    output wire       stack_full,
    output wire       stack_empty,
    output wire       virgin_available
);

    reg [7:0] free_slots;
    reg [7:0] virgin_slots;
    reg [7:0] reusable_slots;
    reg       scope_active;

    // Enabled commands take effect immediately; there is no command queue.
    // 01: enter a nested viewport context, refused while stack_full.
    // 10: leave a context, refused while stack_empty.
    // 00 and 11: no stack operation.
    // Reusable slots are previously visited slots above the current pointer.
    assign stack_full       = (free_slots == 8'd0);
    assign stack_empty      = (stack_ptr == 8'd0);
    assign virgin_available = (virgin_slots != 8'd0);

    initial begin
        stack_ptr      = 8'd0;
        high_water     = 8'd0;
        free_slots     = STACK_DEPTH;
        virgin_slots   = STACK_DEPTH;
        reusable_slots = 8'd0;
        scope_active   = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // Close has priority if both scope events arrive together.
            if (window_close)
                scope_active <= 1'b0;
            else if (window_open)
                scope_active <= 1'b1;

            case (cmd)
                2'b01: begin
                    if (!stack_full) begin
                        stack_ptr  <= stack_ptr + 8'd1;
                        free_slots <= free_slots - 8'd1;
                        if (reusable_slots == 8'd0) begin
                            high_water   <= high_water + 8'd1;
                            virgin_slots <= virgin_slots - 8'd1;
                        end else begin
                            reusable_slots <= reusable_slots - 8'd1;
                        end
                    end
                end
                2'b10: begin
                    if (!stack_empty) begin
                        stack_ptr      <= stack_ptr - 8'd1;
                        free_slots     <= free_slots + 8'd1;
                        reusable_slots <= reusable_slots + 8'd1;
                    end
                end
                default: begin
                end
            endcase
        end
    end

    assert property (!scope_active || !(stack_full && virgin_available));

endmodule
