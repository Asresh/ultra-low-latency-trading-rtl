`timescale 1ns/1ps
`default_nettype none

// Reduce matching orders to one best price and exact displayed quantity.
module mold_book_inside #(
    parameter integer ORDERS = 8,
    localparam integer SIZE_W = $clog2(ORDERS+1),
    localparam integer TOTAL_W = 32+$clog2(ORDERS)
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input wire best_is_high, // A singleton has no price comparison.
    /* verilator lint_on UNUSEDSIGNAL */
    input wire [ORDERS-1:0] eligible,
    input wire [32*ORDERS-1:0] prices, shares,
    output wire [31:0] price,
    output wire [TOTAL_W-1:0] total,
    output wire [SIZE_W-1:0] count
);
    localparam integer LEAVES = 2**$clog2(ORDERS);
    wire [31:0] best [1:2*LEAVES-1];
    wire [TOTAL_W-1:0] quantity [1:2*LEAVES-1];
    wire [SIZE_W-1:0] tree_count [1:2*LEAVES-1];

    for (genvar leaf = 0; leaf < LEAVES; leaf++) begin : g_leaf
        if (leaf < ORDERS) begin : g_order
            assign best[LEAVES+leaf] = eligible[leaf] ? prices[32*leaf+:32] : '0;
            assign quantity[LEAVES+leaf] = eligible[leaf] ? TOTAL_W'(shares[32*leaf+:32]) : '0;
            assign tree_count[LEAVES+leaf] = SIZE_W'(eligible[leaf]);
        end else begin : g_padding
            assign {best[LEAVES+leaf],quantity[LEAVES+leaf],tree_count[LEAVES+leaf]} = '0;
        end
    end

    for (genvar node = 1; node < LEAVES; node++) begin : g_reduce
        localparam integer LEFT = 2*node, RIGHT = 2*node+1;
        wire tie = tree_count[LEFT] != 0 && tree_count[RIGHT] != 0 && best[LEFT] == best[RIGHT];
        wire left_best = tree_count[RIGHT] == 0 || (tree_count[LEFT] != 0 &&
                         (best_is_high ? best[LEFT] > best[RIGHT] : best[LEFT] < best[RIGHT]));
        assign best[node] = left_best ? best[LEFT] : best[RIGHT];
        assign quantity[node] = tie ? quantity[LEFT] + quantity[RIGHT] :
                                left_best ? quantity[LEFT] : quantity[RIGHT];
        assign tree_count[node] = tie ? tree_count[LEFT] + tree_count[RIGHT] :
                               left_best ? tree_count[LEFT] : tree_count[RIGHT];
    end

    assign price = best[1];
    assign total = quantity[1];
    assign count = tree_count[1];
endmodule

`default_nettype wire
