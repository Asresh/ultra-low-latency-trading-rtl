`timescale 1ns/1ps
`default_nettype none

// age_costs is ordered from newest to oldest. A bucket at age A ceases to
// count after window-A additional ticks. Compute the first feasible tick
// from the actual recorded costs, including every cost sharing a tick.
module quota_window_projection #(
    parameter integer COST_W = 12,
    parameter integer HISTORY_LOG = 3,
    localparam integer SPAN = 1 << HISTORY_LOG,
    localparam integer LEN_W = HISTORY_LOG + 1,
    localparam integer SUM_W = COST_W + LEN_W
) (
    input wire [SPAN*COST_W-1:0] age_costs,
    input wire [LEN_W-1:0] window,
    input wire [COST_W-1:0] limit,
    input wire [COST_W-1:0] cost,
    output logic [SUM_W-1:0] usage,
    output logic fits,
    output logic [LEN_W-1:0] wait_ticks
);
    logic [SUM_W-1:0] released;
    logic [SUM_W-1:0] need;
    logic retry_found;

    always @* begin
        usage = '0;
        for (integer age = 0; age < SPAN; age = age + 1)
            if (LEN_W'(age) < window)
                usage = usage + SUM_W'(age_costs[age*COST_W+:COST_W]);

        fits = usage + SUM_W'(cost) <= SUM_W'(limit);
        need = fits ? '0 : usage + SUM_W'(cost) - SUM_W'(limit);
        released = '0;
        wait_ticks = '0;
        retry_found = fits || cost > limit;
        for (integer age = SPAN-1; age >= 0; age = age - 1)
            if (LEN_W'(age) < window) begin
                released = released + SUM_W'(age_costs[age*COST_W+:COST_W]);
                if (!retry_found && released >= need) begin
                    retry_found = 1'b1;
                    wait_ticks = window - LEN_W'(age);
                end
            end
    end
endmodule

`default_nettype wire
