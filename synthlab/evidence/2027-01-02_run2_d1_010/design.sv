module rrip_completion_queue #(
    parameter integer DATA_W = 16, WAY_W = 5, DEPTH = 7,
    parameter integer PTR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH),
    parameter integer COUNT_W = $clog2(DEPTH + 1)
) (
    input wire clk, rst_n, i_ce,
    input wire reserve, output wire reserve_ready,
    input wire [DATA_W-1:0] reserve_budget,
    input wire age_step, finish, output wire finish_ready,
    input wire [WAY_W-1:0] finish_way,
    input wire finish_is_hit, output wire out_valid,
    input wire out_ready, output wire [WAY_W-1:0] out_way,
    output wire out_is_hit,
    output wire [DATA_W-1:0] out_used, out_budget,
    output reg active,
    output reg [PTR_W-1:0] write_ptr, read_ptr,
    output reg [COUNT_W-1:0] count,
    output wire [DEPTH*DATA_W-1:0] used_state, budget_state
);
    localparam [DATA_W-1:0] ZERO = {DATA_W{1'b0}};
    localparam [PTR_W-1:0] PTR_ZERO = {PTR_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    reg [DATA_W-1:0] used [0:DEPTH-1];
    reg [DATA_W-1:0] budget [0:DEPTH-1];
    reg [WAY_W-1:0] way [0:DEPTH-1];
    reg [DEPTH-1:0] done, is_hit;
    wire push = reserve && reserve_ready;
    wire seal = finish && finish_ready;
    wire pop = out_valid && out_ready;
    assign reserve_ready = i_ce && !active && (count < DEPTH);
    assign finish_ready = i_ce && active;
    assign out_valid = i_ce && (count != 0) && done[read_ptr];
    assign out_way = way[read_ptr];
    assign out_is_hit = is_hit[read_ptr];
    assign out_used = used[read_ptr];
    assign out_budget = budget[read_ptr];
    genvar s;
    generate
        for (s = 0; s < DEPTH; s = s + 1) begin : export_state
            assign used_state[s*DATA_W +: DATA_W] = used[s];
            assign budget_state[s*DATA_W +: DATA_W] = budget[s];
        end
    endgenerate
    integer init_slot, reset_slot;
    initial begin
        active = 1'b0;
        write_ptr = PTR_ZERO;
        read_ptr = PTR_ZERO;
        count = COUNT_ZERO;
        done = {DEPTH{1'b0}};
        is_hit = {DEPTH{1'b0}};
        for (init_slot = 0; init_slot < DEPTH; init_slot = init_slot + 1) begin
            used[init_slot] = ZERO;
            budget[init_slot] = ZERO;
            way[init_slot] = {WAY_W{1'b0}};
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;
            write_ptr <= PTR_ZERO;
            read_ptr <= PTR_ZERO;
            count <= COUNT_ZERO;
            done <= {DEPTH{1'b0}};
            is_hit <= {DEPTH{1'b0}};
            for (reset_slot = 0; reset_slot < DEPTH; reset_slot = reset_slot + 1) begin
                used[reset_slot] <= ZERO;
                budget[reset_slot] <= ZERO;
                way[reset_slot] <= {WAY_W{1'b0}};
            end
        end else if (i_ce) begin
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
            if (push) begin
                active <= 1'b1;
                done[write_ptr] <= 1'b0;
                budget[write_ptr] <= reserve_budget;
                used[write_ptr] <= ZERO;
            end
            if (active && age_step) begin
                used[write_ptr] <= used[write_ptr] + 1'b1;
            end
            if (seal) begin
                active <= 1'b0;
                done[write_ptr] <= 1'b1;
                way[write_ptr] <= finish_way;
                is_hit[write_ptr] <= finish_is_hit;
                if (write_ptr == DEPTH-1)
                    write_ptr <= PTR_ZERO;
                else
                    write_ptr <= write_ptr + 1'b1;
            end
            if (pop) begin
                done[read_ptr] <= 1'b0;
                if (read_ptr == DEPTH-1)
                    read_ptr <= PTR_ZERO;
                else
                    read_ptr <= read_ptr + 1'b1;
            end
        end
    end
endmodule

module rrip_replacement_window #(
    parameter integer WAYS = 32,
    parameter integer COUNTER_W = 16,
    parameter integer AGE_SHIFT = 13,
    parameter integer WAY_W = (WAYS <= 1) ? 1 : $clog2(WAYS),
    parameter integer COMPLETION_DEPTH = 7
) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     i_ce,
    input  wire                     in_valid,
    output wire                     in_ready,
    input  wire                     in_is_hit,
    input  wire [WAY_W-1:0]         in_way,
    input  wire [COUNTER_W-1:0]     in_prediction,
    output wire                     out_valid,
    input  wire                     out_ready,
    output wire [WAY_W-1:0]         out_way,
    output wire                     out_is_hit,
    output wire [COUNTER_W-1:0]     out_age_rounds,
    output wire [COUNTER_W-1:0]     out_age_budget
);
    // Supported parameters: COUNTER_W >= 2, WAYS >= 1,
    // and 1 <= AGE_SHIFT < COUNTER_W.
    // Predictions use fixed-point RRIP distances. An unsuccessful victim
    // search ages every line by one quantum, saturating at the maximum.
    // A hit installs the supplied reuse prediction. A miss selects and
    // reinserts a victim. Every accepted command produces one response.
    // Transfers occur only on enabled edges. A pending response does not
    // depend on out_ready, and i_ce low freezes state while rst_n is high.
    localparam [COUNTER_W-1:0] ZERO = {COUNTER_W{1'b0}};
    localparam [COUNTER_W-1:0] ONE = {{(COUNTER_W-1){1'b0}}, 1'b1};
    localparam [WAY_W-1:0] WAY_ZERO = {WAY_W{1'b0}};
    localparam [COUNTER_W-1:0] RRPV_MAX = {COUNTER_W{1'b1}};
    localparam [COUNTER_W-1:0] AGE_QUANTUM = ONE << AGE_SHIFT;
    localparam [COUNTER_W-1:0] AGE_LAST_START = RRPV_MAX - AGE_QUANTUM;
    localparam [COUNTER_W-1:0] INSERT_RRPV = AGE_LAST_START;
    localparam [COUNTER_W-1:0] MAX_AGE_ROUNDS =
        (RRPV_MAX >> AGE_SHIFT) + ONE;
    localparam [COUNTER_W-1:0] INSERT_DISTANCE = ONE;

    reg [COUNTER_W-1:0] rrpv [0:WAYS-1];
    reg searching;
    reg response_full;
    reg [WAY_W-1:0] response_way;
    reg response_is_hit;
    reg before_first_hit;

    // Telemetry for the current global-aging interval. Way zero is a
    // reference line whose distance to saturation bounds search duration.
    reg [COUNTER_W-1:0] age_rounds;
    reg [COUNTER_W-1:0] remaining_rounds;
    reg [COUNTER_W-1:0] initial_budget;

    wire [COUNTER_W-1:0] reference_distance =
        (rrpv[0] == RRPV_MAX) ? ZERO :
        (((RRPV_MAX - ONE - rrpv[0]) >> AGE_SHIFT) + ONE);
    wire [COUNTER_W-1:0] incoming_distance =
        (in_prediction == RRPV_MAX) ? ZERO :
        (((RRPV_MAX - ONE - in_prediction) >> AGE_SHIFT) + ONE);
    localparam integer COMPLETION_PTR_W =
        (COMPLETION_DEPTH <= 1) ? 1 : $clog2(COMPLETION_DEPTH);
    localparam integer COMPLETION_COUNT_W = $clog2(COMPLETION_DEPTH + 1);
    wire completion_ready, completion_finish_ready, completion_active;
    wire [COMPLETION_PTR_W-1:0] completion_wp, completion_rp;
    wire [COMPLETION_COUNT_W-1:0] completion_count;
    wire [COMPLETION_DEPTH*COUNTER_W-1:0] completion_used, completion_budget;
    wire [COUNTER_W-1:0] completion_allowance =
        (in_is_hit && in_way == WAY_ZERO) ? incoming_distance : reference_distance;

    assign in_ready = i_ce && !searching && !response_full &&
                      completion_ready &&
                      (!in_is_hit || (in_way < WAYS));
    wire take_command = in_valid && in_ready;

    reg candidate_found;
    reg [WAY_W-1:0] candidate_way;
    integer scan;
    always @(*) begin
        candidate_found = 1'b0;
        candidate_way = WAY_ZERO;
        for (scan = 0; scan < WAYS; scan = scan + 1) begin
            if (!candidate_found && rrpv[scan] == RRPV_MAX) begin
                candidate_found = 1'b1;
                candidate_way = scan;
            end
        end
    end

    genvar g;
    generate
        for (g = 0; g < WAYS; g = g + 1) begin : prediction_bank
            localparam [WAY_W-1:0] THIS_WAY = g;
            initial rrpv[g] = ZERO;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    rrpv[g] <= ZERO;
                end else if (i_ce) begin
                    if (take_command && in_is_hit && in_way == THIS_WAY) begin
                        rrpv[g] <= in_prediction;
                    end else if (searching && candidate_found &&
                                 candidate_way == THIS_WAY) begin
                        rrpv[g] <= INSERT_RRPV;
                    end else if (searching && !candidate_found) begin
                        if (rrpv[g] >= AGE_LAST_START)
                            rrpv[g] <= RRPV_MAX;
                        else
                            rrpv[g] <= rrpv[g] + AGE_QUANTUM;
                    end
                end
            end
        end
    endgenerate

    rrip_completion_queue #(
        .DATA_W(COUNTER_W), .WAY_W(WAY_W), .DEPTH(COMPLETION_DEPTH)
    ) completion_queue (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce),
        .reserve(take_command), .reserve_ready(completion_ready),
        .reserve_budget(completion_allowance),
        .age_step(searching && !candidate_found),
        .finish(response_full), .finish_ready(completion_finish_ready),
        .finish_way(response_way), .finish_is_hit(response_is_hit),
        .out_valid(out_valid), .out_ready(out_ready),
        .out_way(out_way), .out_is_hit(out_is_hit),
        .out_used(out_age_rounds), .out_budget(out_age_budget),
        .active(completion_active), .write_ptr(completion_wp),
        .read_ptr(completion_rp), .count(completion_count),
        .used_state(completion_used), .budget_state(completion_budget)
    );

    initial begin
        searching = 1'b0;
        response_full = 1'b0;
        response_way = WAY_ZERO;
        response_is_hit = 1'b0;
        before_first_hit = 1'b1;
        age_rounds = ZERO;
        remaining_rounds = MAX_AGE_ROUNDS;
        initial_budget = MAX_AGE_ROUNDS;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            searching <= 1'b0;
            response_full <= 1'b0;
            response_way <= WAY_ZERO;
            response_is_hit <= 1'b0;
            before_first_hit <= 1'b1;
            age_rounds <= ZERO;
            remaining_rounds <= MAX_AGE_ROUNDS;
            initial_budget <= MAX_AGE_ROUNDS;
        end else if (i_ce) begin
            if (response_full) begin
                if (completion_finish_ready)
                    response_full <= 1'b0;
            end else if (searching) begin
                if (candidate_found) begin
                    searching <= 1'b0;
                    response_full <= 1'b1;
                    response_way <= candidate_way;
                    response_is_hit <= 1'b0;
                    if (candidate_way == WAY_ZERO) begin
                        age_rounds <= ZERO;
                        remaining_rounds <= INSERT_DISTANCE;
                        initial_budget <= INSERT_DISTANCE;
                    end
                end else begin
                    age_rounds <= age_rounds + ONE;
                    remaining_rounds <= remaining_rounds - ONE;
                end
            end else if (take_command) begin
                age_rounds <= ZERO;
                if (in_is_hit) begin
                    before_first_hit <= 1'b0;
                    response_full <= 1'b1;
                    response_way <= in_way;
                    response_is_hit <= 1'b1;
                    if (in_way == WAY_ZERO) begin
                        remaining_rounds <= incoming_distance;
                        initial_budget <= incoming_distance;
                    end else begin
                        remaining_rounds <= reference_distance;
                        initial_budget <= reference_distance;
                    end
                end else begin
                    searching <= 1'b1;
                    remaining_rounds <= reference_distance;
                    initial_budget <= reference_distance;
                end
            end
        end
    end

    // Before the first accepted hit, no interval exceeds the aging bound.
    always @(posedge clk)
        if (before_first_hit)
            assert (age_rounds <= MAX_AGE_ROUNDS);

    always @(posedge clk)
        if (out_valid)
            assert (out_age_rounds <= MAX_AGE_ROUNDS);
endmodule
