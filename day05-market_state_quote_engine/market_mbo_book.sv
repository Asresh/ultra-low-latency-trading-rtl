`timescale 1ns/1ps
`default_nettype none
`include "market_liquidity_fields.svh"

module market_mbo_book #(
    parameter integer LEVELS = 16,
    parameter integer SLOTS = 16,
    parameter integer QTY_W = 12,
    localparam integer PRICE_W = $clog2(LEVELS + 1),
    localparam integer ID_W = $clog2(SLOTS + 1),
    localparam integer DEPTH_W = QTY_W + ID_W
) (
    input wire clk,
    input wire rst,
    input wire clear_book,
    input wire commit,
    input wire [3:0] op,
    input wire [ID_W-1:0] id,
    input wire [ID_W-1:0] replacement,
    input wire side,
    input wire [PRICE_W-1:0] price,
    input wire [QTY_W-1:0] quantity,
    output logic [3:0] error_code,
    output wire order_present,
    output wire order_side,
    output wire [PRICE_W-1:0] order_price,
    output wire [QTY_W-1:0] order_quantity,
    output wire [DEPTH_W-1:0] queried_depth,
    output wire [ID_W-1:0] queried_count,
    output wire bbo_bid_present,
    output wire bbo_ask_present,
    output wire [PRICE_W-1:0] bbo_bid,
    output wire [PRICE_W-1:0] bbo_ask,
    output wire [DEPTH_W-1:0] bbo_bid_qty,
    output wire [DEPTH_W-1:0] bbo_ask_qty,
    output wire [ID_W-1:0] bbo_bid_count,
    output wire [ID_W-1:0] bbo_ask_count,
    output logic [ID_W-1:0] live_count
);
    wire [2*`ML_LEG_W(PRICE_W,DEPTH_W,ID_W,QTY_W)-1:0] unused_flow;
    wire [SLOTS*(2+PRICE_W+QTY_W)-1:0] unused_book_image;
    market_mbo_book_core #(.LEVELS(LEVELS), .SLOTS(SLOTS), .QTY_W(QTY_W))
        implementation (.flow(unused_flow), .book_image(unused_book_image), .*);
endmodule

`default_nettype wire
