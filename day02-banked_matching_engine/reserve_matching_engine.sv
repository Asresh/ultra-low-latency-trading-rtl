`timescale 1ns/1ps
`default_nettype none
`include "reserve_codes.svh"

// Banked entry point for reserve orders. The original matching top retains
// its smaller ABI and cycle contract.
module reserve_matching_engine #(
    parameter integer BANKS = 3,
    parameter integer PRICE_LEVELS = 12,
    parameter integer ORDER_SLOTS = 12,
    parameter integer QTY_W = 16,
    parameter integer OWNER_W = 8,
    parameter integer TAG_W = 16,
    parameter integer SEQ_W = 16,
    parameter integer CMD_DEPTH = 4,
    parameter integer EVENT_DEPTH = 4,
    localparam integer BANK_W = $clog2(BANKS + 1),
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
    input  wire [BANK_W-1:0]     s_bank,
    input  wire [TAG_W-1:0]      s_tag,
    input  wire [COMMAND_W-1:0]  s_command,
    output wire                  m_valid,
    input  wire                  m_ready,
    output wire [BANK_W-1:0]     m_bank,
    output wire [TAG_W-1:0]      m_tag,
    output wire [SEQ_W-1:0]      m_command_sequence,
    output wire [SEQ_W-1:0]      m_event_sequence,
    output wire [ID_W-1:0]       m_order_id,
    output wire [RESULT_W-1:0]   m_result
);
    wire [BANKS-1:0] unused_ready, unused_open;
    wire unused_publish, unused_discard;
    reserve_matching_core #(
        .BANKS(BANKS),.PRICE_LEVELS(PRICE_LEVELS),.ORDER_SLOTS(ORDER_SLOTS),.QTY_W(QTY_W),
        .OWNER_W(OWNER_W), .ENABLE_OCO(ENABLE_OCO),.TAG_W(TAG_W),.SEQ_W(SEQ_W),.CMD_DEPTH(CMD_DEPTH),.EVENT_DEPTH(EVENT_DEPTH)
    ) engine (
        .publish_mask({BANKS{1'b0}}),.discard_mask({BANKS{1'b0}}),
        .cohort_ready(unused_ready),.cohort_open(unused_open),
        .publish_fire(unused_publish),.discard_fire(unused_discard),.*
    );
endmodule

`default_nettype wire
