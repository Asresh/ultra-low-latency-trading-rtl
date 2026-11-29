`timescale 1ns/1ps
`default_nettype none

// An opt-in account and firm overlay around the base pre-trade risk gateway.
// The native gateway owns order generations, fills and per-key limits.
module risk_portfolio_gateway #(
    parameter integer NUM_ACCOUNTS = 3,
    parameter integer NUM_INSTRUMENTS = 3,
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
    localparam integer AMOUNT_W = PRICE_W + QTY_W,
    localparam integer TOTAL_W = AMOUNT_W + $clog2(ORDER_SLOTS + 2*NUM_ACCOUNTS*NUM_INSTRUMENTS + 1),
    localparam integer NATIVE_W = 3 + TAG_W + ACCOUNT_W + INSTRUMENT_W + 1 + SLOT_W +
                    GEN_W + EVENT_W + 5 + 1 + QTY_W + PRICE_W + 3*AMOUNT_W + COUNT_W
) (
    input  wire                         clk,
    input  wire                         rst,
    input  wire                         halt_req,
    output wire                         halted,

    input  wire                         cfg_valid,
    output wire                         cfg_ready,
    input  wire [ACCOUNT_W-1:0]         cfg_account,
    input  wire [INSTRUMENT_W-1:0]      cfg_instrument,
    input  wire                         cfg_sell,
    input  wire                         cfg_enable,
    input  wire [PRICE_W-1:0]           cfg_min_price,
    input  wire [PRICE_W-1:0]           cfg_max_price,
    input  wire [QTY_W-1:0]             cfg_max_order_qty,
    input  wire [AMOUNT_W-1:0]          cfg_max_open_notional,
    input  wire [COUNT_W-1:0]           cfg_max_open_orders,

    input  wire                         s_valid,
    output wire                         s_ready,
    input  wire [2:0]                   s_op,
    input  wire [TAG_W-1:0]             s_tag,
    input  wire [ACCOUNT_W-1:0]         s_account,
    input  wire [INSTRUMENT_W-1:0]      s_instrument,
    input  wire                         s_sell,
    input  wire [SLOT_W-1:0]            s_slot,
    input  wire [GEN_W-1:0]             s_generation,
    input  wire [EVENT_W-1:0]           s_event_seq,
    input  wire [PRICE_W-1:0]           s_price,
    input  wire [QTY_W-1:0]             s_qty,

    output wire                         m_valid,
    input  wire                         m_ready,
    output logic [NATIVE_W-1:0]         m_native,
    output logic [2:0]                  m_portfolio_reason,
    output logic [TOTAL_W-1:0]          m_account_gross,
    output logic [TOTAL_W-1:0]          m_account_turnover,
    output logic [COUNT_W-1:0]          m_account_orders,
    output logic [TOTAL_W-1:0]          m_firm_gross,
    output logic [TOTAL_W-1:0]          m_firm_turnover,
    output logic [COUNT_W-1:0]          m_firm_orders,
    output logic [31:0]                 m_epoch,

    input  wire                         ctl_valid,
    output wire                         ctl_ready,
    input  wire [1:0]                   ctl_op,
    input  wire                         ctl_firm,
    input  wire [ACCOUNT_W-1:0]         ctl_account,
    input  wire [2:0]                   ctl_mask,
    input  wire [TOTAL_W-1:0]           ctl_gross_limit,
    input  wire [COUNT_W-1:0]           ctl_count_limit,
    input  wire [TOTAL_W-1:0]           ctl_usage_limit,
    input  wire [31:0]                  ctl_epoch,
    output wire                         ctl_m_valid,
    input  wire                         ctl_m_ready,
    output logic [2:0]                  ctl_m_status,
    output logic [2:0]                  ctl_m_mask,
    output logic [TOTAL_W-1:0]          ctl_m_gross_limit,
    output logic [COUNT_W-1:0]          ctl_m_count_limit,
    output logic [TOTAL_W-1:0]          ctl_m_usage_limit,
    output logic [TOTAL_W-1:0]          ctl_m_gross,
    output logic [TOTAL_W-1:0]          ctl_m_turnover,
    output logic [COUNT_W-1:0]          ctl_m_orders,
    output logic [31:0]                 ctl_m_epoch
);
    wire unused_context, unused_idle;
    wire [31:0] unused_epoch;
    risk_portfolio_context #(
        .NUM_ACCOUNTS(NUM_ACCOUNTS), .NUM_INSTRUMENTS(NUM_INSTRUMENTS), .ORDER_SLOTS(ORDER_SLOTS),
        .TAG_W(TAG_W), .PRICE_W(PRICE_W), .QTY_W(QTY_W), .GEN_W(GEN_W), .EVENT_W(EVENT_W)
    ) gateway (
        .context_write(1'b0), .context_index(32'b0), .context_in(1'b0),
        .context_out(unused_context), .context_idle(unused_idle), .context_epoch(unused_epoch), .*
    );
endmodule

`default_nettype wire
