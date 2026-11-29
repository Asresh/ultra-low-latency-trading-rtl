`timescale 1ns/1ps
`default_nettype none
`include "market_codes.svh"
`include "market_liquidity_fields.svh"

// Track visible depletion at one price level over one fixed observation window.
module market_refill_episode #(
    parameter integer QTY_W=12,
    parameter integer DEPTH_W=17,
    parameter integer SEQ_W=16,
    parameter integer VOLUME_W=20,
    parameter integer WINDOW_TICKS=8,
    localparam integer AGE_W=$clog2(WINDOW_TICKS+1),
    localparam integer RECORD_W=`ML_EPISODE_W(SEQ_W,DEPTH_W,VOLUME_W,AGE_W)
) (
    input wire clk, rst, clear, enabled, tick,
    input wire touch,
    input wire [3:0] op,
    input wire [SEQ_W-1:0] observed_sequence,
    input wire [DEPTH_W-1:0] depth_before, depth_after,
    input wire [QTY_W-1:0] removal, addition,
    output wire [RECORD_W-1:0] current_record, closed_record
);
    typedef struct packed {
        logic [2:0] reason;
        logic [SEQ_W-1:0] first_sequence, last_sequence;
        logic [AGE_W-1:0] age;
        logic [DEPTH_W-1:0] opening_depth, lowest_depth;
        logic [VOLUME_W-1:0] executed, new_refill, replace_refill, cancelled, moved_away, requeued;
    } record_t;

    record_t current, last, next_record, overflow_record, initial_record;
    wire open = current.reason == `ML_OPEN;
    wire execute = touch && op == `MOP_EXECUTE;
    wire cancel = touch && (op == `MOP_CANCEL || op == `MOP_DELETE);
    wire replace = touch && op == `MOP_REPLACE;
    wire add = touch && op == `MOP_ADD;
    wire [QTY_W-1:0] growth = addition > removal ? addition-removal : '0;
    wire [QTY_W-1:0] reduction = removal > addition ? removal-addition : '0;
    wire [QTY_W-1:0] turnover = addition < removal ? addition : removal;
    wire [VOLUME_W-1:0] debt = current.executed-current.new_refill-current.replace_refill;
    wire [VOLUME_W-1:0] refill = VOLUME_W'(growth) > debt ? debt : VOLUME_W'(growth);

    wire [VOLUME_W:0] exec_sum =
        {1'b0,current.executed} + (execute ? (VOLUME_W+1)'(removal) : '0);
    wire [VOLUME_W:0] cancel_sum =
        {1'b0,current.cancelled} + (cancel ? (VOLUME_W+1)'(removal) : '0);
    wire [VOLUME_W:0] move_sum =
        {1'b0,current.moved_away} + (replace ? (VOLUME_W+1)'(reduction) : '0);
    wire [VOLUME_W:0] requeue_sum =
        {1'b0,current.requeued} + (replace ? (VOLUME_W+1)'(turnover) : '0);
    wire overflow = exec_sum[VOLUME_W] || cancel_sum[VOLUME_W] ||
                    move_sum[VOLUME_W] || requeue_sum[VOLUME_W];
    wire refilled = (add || replace) && refill == debt && debt != 0;
    wire expired = tick && current.age == AGE_W'(WINDOW_TICKS-1);

    assign current_record = current;
    assign closed_record = last;

    always @* begin
        initial_record = '0;
        initial_record.reason = `ML_OPEN;
        initial_record.first_sequence = observed_sequence;
        initial_record.last_sequence = observed_sequence;
        initial_record.opening_depth = depth_before;
        initial_record.lowest_depth = depth_after;
        initial_record.executed = VOLUME_W'(removal);

        next_record = current;
        if (tick)
            next_record.age = current.age + 1'b1;
        if (touch || expired)
            next_record.last_sequence = observed_sequence;
        if (touch && depth_after < current.lowest_depth)
            next_record.lowest_depth = depth_after;
        next_record.executed = exec_sum[VOLUME_W-1:0];
        next_record.cancelled = cancel_sum[VOLUME_W-1:0];
        next_record.moved_away = move_sum[VOLUME_W-1:0];
        next_record.requeued = requeue_sum[VOLUME_W-1:0];
        if (add)
            next_record.new_refill = current.new_refill + refill;
        if (replace)
            next_record.replace_refill = current.replace_refill + refill;
        if (refilled)
            next_record.reason = `ML_REPLENISHED;
        else if (expired)
            next_record.reason = `ML_EXPIRED;

        // An unrepresentable event stops the episode. The quantity fields
        // preserve the exact prefix, with the excluded event's cursor and age.
        overflow_record = current;
        overflow_record.reason = `ML_OVERFLOW;
        overflow_record.last_sequence = observed_sequence;
        overflow_record.age = next_record.age;
    end

    always_ff @(posedge clk) begin
        if (rst || clear) begin
            current <= '0;
            last <= '0;
        end else if (enabled) begin
            if (!open) begin
                if (execute)
                    current <= initial_record;
            end else if (overflow || refilled || expired) begin
                last <= overflow ? overflow_record : next_record;
                current <= '0;
            end else begin
                current <= next_record;
            end
        end
    end

`ifdef FORMAL_LIQUIDITY
    logic initialized = 0;
    always @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (touch && op == `MOP_EXECUTE)
            assume(removal != 0);
        if (initialized && !$past(rst || clear) && !rst) begin
            if (open) begin
                assert(current.executed != 0 && debt != 0);
                assert(current.age < WINDOW_TICKS);
                assert(current.new_refill <= current.executed - current.replace_refill);
            end
            if (last.reason == `ML_REPLENISHED)
                assert(last.executed == last.new_refill + last.replace_refill);
            if (last.reason == `ML_EXPIRED)
                assert(last.age == WINDOW_TICKS);
            if (!$past(enabled))
                assert($stable({current,last}));
            if ($past(enabled && open && overflow)) begin
                assert(last.reason == `ML_OVERFLOW);
                assert(last.executed == $past(current.executed) &&
                       last.new_refill == $past(current.new_refill) &&
                       last.replace_refill == $past(current.replace_refill) &&
                       last.requeued == $past(current.requeued));
            end
            cover(last.reason == `ML_REPLENISHED);
            cover(last.reason == `ML_EXPIRED);
            cover(last.reason == `ML_OVERFLOW);
        end
    end
`endif
endmodule

`default_nettype wire
