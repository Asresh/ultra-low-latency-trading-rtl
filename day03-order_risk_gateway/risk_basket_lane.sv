`timescale 1ns/1ps
`default_nettype none

// Packed interfaces keep the dual-context router separate from the native
// portfolio ABI. This lane instantiates the original authentication datapath.
module risk_basket_lane #(
    parameter integer NUM_ACCOUNTS=3, NUM_INSTRUMENTS=3, ORDER_SLOTS=8,
    parameter integer TAG_W=16, PRICE_W=24, QTY_W=16, GEN_W=8, EVENT_W=12,
    parameter integer CONTEXT_W=1,
    localparam integer A=NUM_ACCOUNTS>1 ? $clog2(NUM_ACCOUNTS) : 1,
    localparam integer I=NUM_INSTRUMENTS>1 ? $clog2(NUM_INSTRUMENTS) : 1,
    localparam integer S=ORDER_SLOTS>1 ? $clog2(ORDER_SLOTS) : 1,
    localparam integer C=$clog2(ORDER_SLOTS+1),
    localparam integer N=PRICE_W+QTY_W,
    localparam integer T=N+$clog2(ORDER_SLOTS+2*NUM_ACCOUNTS*NUM_INSTRUMENTS+1),
    localparam integer REQUEST_W=4+TAG_W+A+I+S+GEN_W+EVENT_W+N,
    localparam integer NATIVE_W=REQUEST_W+6+3*N+C,
    localparam integer RECEIPT_W=NATIVE_W+3+4*T+2*C+32,
    localparam integer POLICY_W=A+I+2+2*PRICE_W+QTY_W+N+C,
    localparam integer CONTROL_W=6+A+2*T+C+32,
    localparam integer CONTROL_REPLY_W=6+4*T+2*C+32
) (
    input wire clk, rst, halt_req,
    output wire halted,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire [POLICY_W-1:0] cfg_word,
    input wire s_valid,
    output wire s_ready,
    input wire [REQUEST_W-1:0] s_order,
    output wire m_valid,
    input wire m_ready,
    output wire [RECEIPT_W-1:0] m_receipt,
    input wire ctl_valid,
    output wire ctl_ready,
    input wire [CONTROL_W-1:0] ctl_word,
    output wire ctl_m_valid,
    input wire ctl_m_ready,
    output wire [CONTROL_REPLY_W-1:0] ctl_receipt,
    input wire context_write,
    input wire [31:0] context_index,
    input wire [CONTEXT_W-1:0] context_in,
    output wire [CONTEXT_W-1:0] context_out,
    output wire context_idle,
    output wire [31:0] context_epoch
);
    wire [A-1:0] s_account,cfg_account,ctl_account;
    wire [I-1:0] s_instrument,cfg_instrument;
    wire [S-1:0] s_slot;
    wire [C-1:0] cfg_max_open_orders,ctl_count_limit;
    wire [2:0] s_op,ctl_mask;
    wire [1:0] ctl_op;
    wire [TAG_W-1:0] s_tag;
    wire [GEN_W-1:0] s_generation;
    wire [EVENT_W-1:0] s_event_seq;
    wire cfg_sell,cfg_enable,s_sell,ctl_firm;
    wire [PRICE_W-1:0] s_price,cfg_min_price,cfg_max_price;
    wire [QTY_W-1:0] s_qty,cfg_max_order_qty;
    wire [N-1:0] cfg_max_open_notional;
    wire [T-1:0] ctl_gross_limit,ctl_usage_limit;
    wire [31:0] ctl_epoch;
    assign {s_op,s_tag,s_account,s_instrument,s_sell,s_slot,s_generation,s_event_seq,s_price,s_qty}=s_order;
    assign {cfg_account,cfg_instrument,cfg_sell,cfg_enable,cfg_min_price,cfg_max_price,
            cfg_max_order_qty,cfg_max_open_notional,cfg_max_open_orders}=cfg_word;
    assign {ctl_op,ctl_firm,ctl_account,ctl_mask,ctl_gross_limit,ctl_count_limit,ctl_usage_limit,ctl_epoch}=ctl_word;

    wire [NATIVE_W-1:0] m_native;
    wire [2:0] m_portfolio_reason,ctl_m_status,ctl_m_mask;
    wire [T-1:0] m_account_gross,m_account_turnover,m_firm_gross,m_firm_turnover;
    wire [T-1:0] ctl_m_gross_limit,ctl_m_usage_limit,ctl_m_gross,ctl_m_turnover;
    wire [C-1:0] m_account_orders,m_firm_orders,ctl_m_count_limit,ctl_m_orders;
    wire [31:0] m_epoch,ctl_m_epoch;
    assign m_receipt={m_native,m_portfolio_reason,m_account_gross,m_account_turnover,
                      m_account_orders,m_firm_gross,m_firm_turnover,m_firm_orders,m_epoch};
    assign ctl_receipt={ctl_m_status,ctl_m_mask,ctl_m_gross_limit,ctl_m_count_limit,
                        ctl_m_usage_limit,ctl_m_gross,ctl_m_turnover,ctl_m_orders,ctl_m_epoch};
    risk_portfolio_context #(
        .NUM_ACCOUNTS(NUM_ACCOUNTS),.NUM_INSTRUMENTS(NUM_INSTRUMENTS),.ORDER_SLOTS(ORDER_SLOTS),
        .TAG_W(TAG_W),.PRICE_W(PRICE_W),.QTY_W(QTY_W),.GEN_W(GEN_W),.EVENT_W(EVENT_W),
        .CONTEXT_W(CONTEXT_W)
    ) portfolio (.*);
endmodule

`default_nettype wire
