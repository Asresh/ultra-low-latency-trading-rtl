`timescale 1ns/1ps
`default_nettype none

module hft_order_risk_gateway #(
    parameter integer NUM_ACCOUNTS = 2,
    parameter integer NUM_INSTRUMENTS = 2,
    parameter integer ORDER_SLOTS = 8,
    parameter integer TAG_W = 16,
    parameter integer PRICE_W = 24,
    parameter integer QTY_W = 16,
    parameter integer GEN_W = 8,
    parameter integer EVENT_W = 12,
    localparam integer ACCOUNT_W = NUM_ACCOUNTS > 1 ? $clog2(NUM_ACCOUNTS) : 1,
    localparam integer INSTRUMENT_W = NUM_INSTRUMENTS > 1 ? $clog2(NUM_INSTRUMENTS) : 1,
    localparam integer SLOT_W = ORDER_SLOTS > 1 ? $clog2(ORDER_SLOTS) : 1,
    localparam integer COUNT_W = $clog2(ORDER_SLOTS + 1),
    localparam integer NOTIONAL_W = PRICE_W + QTY_W
) (
    input  wire                   clk,
    input  wire                   rst,
    input  wire                   halt_req,
    output wire                   halted,
    input  wire                   cfg_valid,
    output wire                   cfg_ready,
    input  wire [ACCOUNT_W-1:0]   cfg_account,
    input  wire [INSTRUMENT_W-1:0] cfg_instrument,
    input  wire                   cfg_sell,
    input  wire                   cfg_enable,
    input  wire [PRICE_W-1:0]     cfg_min_price,
    input  wire [PRICE_W-1:0]     cfg_max_price,
    input  wire [QTY_W-1:0]       cfg_max_order_qty,
    input  wire [NOTIONAL_W-1:0]  cfg_max_open_notional,
    input  wire [COUNT_W-1:0]     cfg_max_open_orders,
    input  wire                   s_valid,
    output wire                   s_ready,
    input  wire [2:0]             s_op,
    input  wire [TAG_W-1:0]       s_tag,
    input  wire [ACCOUNT_W-1:0]   s_account,
    input  wire [INSTRUMENT_W-1:0] s_instrument,
    input  wire                   s_sell,
    input  wire [SLOT_W-1:0]      s_slot,
    input  wire [GEN_W-1:0]       s_generation,
    input  wire [EVENT_W-1:0]     s_event_seq,
    input  wire [PRICE_W-1:0]     s_price,
    input  wire [QTY_W-1:0]       s_qty,
    output wire                   m_valid,
    input  wire                   m_ready,
    output wire [2:0]             m_op,
    output wire [TAG_W-1:0]       m_tag,
    output wire [ACCOUNT_W-1:0]   m_account,
    output wire [INSTRUMENT_W-1:0] m_instrument,
    output wire                   m_sell,
    output wire [SLOT_W-1:0]      m_slot,
    output wire [GEN_W-1:0]       m_generation,
    output wire [EVENT_W-1:0]     m_event_seq,
    output wire [4:0]             m_code,
    output wire                   m_slot_live,
    output wire [QTY_W-1:0]       m_leaves,
    output wire [PRICE_W-1:0]     m_limit_price,
    output wire [NOTIONAL_W-1:0]  m_reserved,
    output wire [NOTIONAL_W-1:0]  m_open_notional,
    output wire [NOTIONAL_W-1:0]  m_executed_notional,
    output wire [COUNT_W-1:0]     m_open_orders
);
    wire unused_context, unused_idle;
    risk_native_context #(
        .NUM_ACCOUNTS(NUM_ACCOUNTS), .NUM_INSTRUMENTS(NUM_INSTRUMENTS), .ORDER_SLOTS(ORDER_SLOTS),
        .TAG_W(TAG_W), .PRICE_W(PRICE_W), .QTY_W(QTY_W), .GEN_W(GEN_W), .EVENT_W(EVENT_W)
    ) engine (
        .context_write(1'b0), .context_index(32'b0), .context_in(1'b0),
        .context_out(unused_context), .context_idle(unused_idle), .*
    );
endmodule

`default_nettype wire
