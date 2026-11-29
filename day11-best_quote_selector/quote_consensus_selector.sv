`timescale 1ns/1ps
`default_nettype none

module quote_consensus_selector #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    parameter integer PRICE_W=20,
    parameter integer QTY_W=14,
    parameter integer TIME_W=16,
    parameter integer SEQ_W=12,
    parameter integer TAG_W=16,
    parameter integer WEIGHT_W=5,
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1),
    localparam integer MID_W=PRICE_W+1,
    localparam integer SUM_W=WEIGHT_W+VENUE_W,
    localparam integer RECORD_W=2*(PRICE_W+QTY_W)+TIME_W+SEQ_W
) (
    input wire clk,rst,
    input wire [TIME_W-1:0] now_tick,
    input wire cmd_valid,
    output wire cmd_ready,
    input wire [2:0] cmd_op,
    input wire [INST_W-1:0] cmd_instrument,
    input wire [VENUE_W-1:0] cmd_venue,
    input wire [SEQ_W-1:0] cmd_sequence,
    input wire [PRICE_W-1:0] cmd_bid_price,cmd_ask_price,
    input wire [QTY_W-1:0] cmd_bid_qty,cmd_ask_qty,
    input wire [TAG_W-1:0] cmd_tag,
    output wire ack_valid,
    input wire ack_ready,
    output wire [3:0] ack_code,
    output wire [TAG_W-1:0] ack_tag,

    input wire query_valid,
    output wire query_ready,
    input wire [INST_W-1:0] query_instrument,
    input wire [TAG_W-1:0] query_tag,
    input wire [15:0] query_policy,
    input wire [TIME_W-1:0] query_max_age,
    input wire [PRICE_W-1:0] query_max_spread,
    input wire [MID_W-1:0] query_deviation,
    input wire [VENUES-1:0] query_venues,
    input wire [VENUES*WEIGHT_W-1:0] query_weights,
    input wire [VENUE_W-1:0] query_min_venues,
    input wire [SUM_W-1:0] query_min_weight,

    output wire result_valid,
    input wire result_ready,
    output wire [TAG_W-1:0] result_tag,
    output wire [15:0] result_policy,
    output wire [TIME_W-1:0] result_tick,
    output wire [2:0] result_status,
    output wire [VENUES-1:0] result_candidates,result_stale,result_one_sided,result_wide,
    output wire [VENUES-1:0] result_inliers,
    output wire [VENUE_W-1:0] result_inlier_count,
    output wire [SUM_W-1:0] result_weight,result_inlier_weight,
    output wire [MID_W-1:0] result_lower,result_median,result_upper,result_reference
);
    wire [VENUES-1:0] read_enabled,read_present;
    wire [VENUES*RECORD_W-1:0] read_records;

    quote_store #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),.QTY_W(QTY_W),
        .TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.INST_W(INST_W),.VENUE_W(VENUE_W))
    store (.read_instrument(query_instrument),.*);

    quote_midpoint_consensus #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),
        .QTY_W(QTY_W),.TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.WEIGHT_W(WEIGHT_W),
        .INST_W(INST_W)) consensus (.*);
endmodule

`default_nettype wire
