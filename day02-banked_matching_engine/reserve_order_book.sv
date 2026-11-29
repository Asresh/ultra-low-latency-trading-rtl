`timescale 1ns/1ps
`default_nettype none
`include "reserve_codes.svh"

// Single-clock reserve book. Dense age ranks keep priority exact with no
// deadline on how long an order can remain live.
module reserve_order_book #(
    parameter integer PRICE_LEVELS = 12,
    parameter integer ORDER_SLOTS = 12,
    parameter integer QTY_W = 16,
    parameter integer OWNER_W = 8,
    parameter bit ENABLE_OCO = 1'b0,
    localparam integer PRICE_W = $clog2(PRICE_LEVELS + 1),
    localparam integer ID_W = $clog2(ORDER_SLOTS + 1),
    localparam integer SUM_W = QTY_W + ID_W,
    localparam integer COMMAND_W = 8 + ID_W + PRICE_W + 3*QTY_W + OWNER_W,
    localparam integer RESULT_W = 11 + ID_W + PRICE_W + 5*QTY_W
                                + OWNER_W + 2*SUM_W + ID_W
) (
    input  wire                  clk,
    input  wire                  rst,
    input  wire                  s_valid,
    output wire                  s_ready,
    input  wire [COMMAND_W-1:0]  s_command,
    output wire                  m_valid,
    input  wire                  m_ready,
    output wire [RESULT_W-1:0]   m_result
);
    wire unused_ready, unused_open;
    reserve_order_book_core #(
        .PRICE_LEVELS(PRICE_LEVELS),.ORDER_SLOTS(ORDER_SLOTS),.QTY_W(QTY_W),.OWNER_W(OWNER_W), .ENABLE_OCO(ENABLE_OCO)
    ) engine (
        .cohort_apply(1'b0),.cohort_discard(1'b0),
        .cohort_ready(unused_ready),.cohort_open(unused_open),.*
    );
endmodule

`default_nettype wire
