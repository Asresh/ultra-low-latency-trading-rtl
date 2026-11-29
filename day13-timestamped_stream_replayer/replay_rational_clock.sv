`timescale 1ns/1ps
`default_nettype none

// Hold a run's exact source-ticks-per-wall-edge ratio in Euclidean form.
module replay_rational_clock (
    input wire clk,
    input wire rst,
    input wire start,
    input wire monitor,
    input wire advance,
    input wire [63:0] wall_tick,
    input wire [15:0] rate_integer,
    input wire [15:0] rate_fraction,
    input wire [15:0] rate_denominator,
    output wire rate_good,
    output wire wall_break,
    output wire [16:0] tick_step,
    output logic [15:0] phase,
    output logic [63:0] start_wall,
    output logic clock_fault,
    output logic [63:0] fault_expected,
    output logic [63:0] fault_observed
);
    logic [15:0] increment, numerator, denominator;
    logic [63:0] previous_wall;
    wire [63:0] expected_wall = previous_wall+1'b1;
    wire [16:0] phase_sum = 17'(phase)+17'(numerator);
    wire carry = phase_sum >= 17'(denominator);
    wire [15:0] next_phase = carry ? 16'(phase_sum-17'(denominator)) : phase_sum[15:0];

    assign rate_good = rate_denominator != 0 && rate_fraction < rate_denominator &&
                       (rate_integer != 0 || rate_fraction != 0);
    assign wall_break = !rst && monitor && !clock_fault && wall_tick != expected_wall;
    assign tick_step = {1'b0,increment}+17'(carry);

    always_ff @(posedge clk) begin
        if (rst) begin
            {increment,numerator,denominator,phase} <= {16'd1,16'd0,16'd1,16'd0};
            {start_wall,previous_wall,clock_fault,fault_expected,fault_observed} <= '0;
        end else if (start) begin
            {increment,numerator,denominator,phase} <= {rate_integer,rate_fraction,rate_denominator,16'd0};
            {start_wall,previous_wall} <= {wall_tick,wall_tick};
            {clock_fault,fault_expected,fault_observed} <= '0;
        end else begin
            if (monitor && !clock_fault && !wall_break)
                previous_wall <= wall_tick;
            if (wall_break) begin
                clock_fault <= 1;
                {fault_expected,fault_observed} <= {expected_wall,wall_tick};
            end
            if (advance)
                phase <= next_phase;
        end
    end
`ifdef FORMAL_RATIONAL_REPLAY
    logic initialized = 0;
    always @(posedge clk) begin
        initialized <= 1;
        if (initialized && !rst && $past(!rst)) begin
            assert (denominator != 0 && numerator < denominator && phase < denominator);
            assert (next_phase < denominator);
            assert (17'(next_phase)+(carry ? 17'(denominator) : 17'd0) == phase_sum);
            if (start)
                assert (rate_good);
            if (advance)
                assert (!wall_break);
            if ($past(start)) begin
                assert (phase == 0 && start_wall == $past(wall_tick) && !clock_fault);
            end else if ($past(advance)) begin
                assert (phase == $past(next_phase));
            end else begin
                assert ($stable(phase));
            end
            if ($past(wall_break))
                assert (clock_fault && fault_expected == $past(expected_wall) &&
                        fault_observed == $past(wall_tick));
            if ($past(clock_fault && !start))
                assert (clock_fault && $stable({fault_expected,fault_observed}));
        end
    end
`endif
endmodule

`default_nettype wire
