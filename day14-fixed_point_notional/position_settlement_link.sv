`timescale 1ns/1ps
`default_nettype none
`include "position_basis_fields.svh"

// Preserve ordered trade identity through the native two-lane notional path.
module position_settlement_link #(
    parameter integer PRICE_FRAC=8,
    parameter integer BOOKS=4,
    parameter integer POS_W=32,
    parameter integer PNL_W=32+POS_W+4,
    parameter integer EPOCH_W=16,
    parameter integer SEQ_W=32,
    localparam integer BOOK_W=$clog2(BOOKS+1),
    localparam integer BASIS_W=32+POS_W,
    localparam integer STATE_W=`PB_STATE_W(POS_W,BASIS_W,PNL_W)
) (
    input wire clk, rst,
    input wire s_valid,
    output wire s_ready,
    input wire [2:0] s_op,
    input wire [BOOK_W-1:0] s_book,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [SEQ_W-1:0] s_sequence,
    input wire [15:0] s_tag,
    input wire [31:0] s_price, s_quantity,
    input wire s_sell,
    input wire [15:0] s_fee_bps,
    input wire [1:0] s_round,
    input wire s_limit_en,
    input wire [63:0] s_limit,
    input wire [STATE_W-1:0] s_seed,

    output wire m_valid,
    input wire m_ready,
    output wire [2:0] m_op, m_native_status,
    output wire [3:0] m_status,
    output wire [BOOK_W-1:0] m_book,
    output wire [EPOCH_W-1:0] m_epoch,
    output wire [SEQ_W-1:0] m_next_sequence,
    output wire [15:0] m_tag,
    output wire m_active, m_exhausted,
    output wire [STATE_W-1:0] m_state,
    output wire [BASIS_W-1:0] m_released, m_opened,
    output wire signed [BASIS_W:0] m_realized_delta, m_unrealized,
    output wire signed [PNL_W-1:0] m_net,
    output wire [1:0] waiting_trades
);
    typedef struct packed {
        logic [15:0] ticket;
        logic [BOOK_W-1:0] book;
        logic [EPOCH_W-1:0] epoch;
        logic [SEQ_W-1:0] sequence_id;
        logic [15:0] tag;
        logic [31:0] price, quantity;
        logic sell, bad_seed;
    } trade_t;

    trade_t trades [0:1];
    trade_t front, incoming;
    logic [15:0] next_ticket;
    logic write_slot, read_slot;
    logic [1:0] used;
    wire native_s_ready, native_m_valid;
    wire [212:0] native_reply;
    wire [1:0] native_outstanding;
    wire ledger_ready;
    wire fill=s_op==`PB_FILL;
    wire native_offer=!rst && s_valid && fill && used<2;
    wire from_native=used!=0;
    wire native_take=from_native && ledger_ready;
    wire pushed=native_offer && native_s_ready;
    wire popped=native_m_valid && native_take;
    wire control_fields=|{s_fee_bps,s_round,s_limit_en,s_limit};

    assign waiting_trades=used;
    assign s_ready=!rst && (fill ? used<2 && native_s_ready : !from_native && ledger_ready);
    assign front=trades[read_slot];
    assign incoming={next_ticket,s_book,s_epoch,s_sequence,s_tag,s_price,s_quantity,s_sell,(|s_seed)};

    notional_pair #(.PRICE_FRAC(PRICE_FRAC)) native (
        .clk,.rst,.s_valid(native_offer),.s_ready(native_s_ready),
        .s_request({next_ticket,s_price,s_quantity,s_fee_bps,s_round,s_sell,s_limit_en,s_limit}),
        .m_valid(native_m_valid),.m_ready(native_take),.m_reply(native_reply),
        .outstanding(native_outstanding)
    );

    wire [15:0] native_ticket;
    wire [2:0] native_status;
    wire native_side;
    wire [63:0] native_fee;
    wire [128:0] unused_native_amounts;
    assign {native_ticket,native_status,native_side,unused_native_amounts[128:65],
            native_fee,unused_native_amounts[64:0]}=native_reply;

    localparam integer FEE_SCALE_W=65+PRICE_FRAC > PNL_W ? 65+PRICE_FRAC : PNL_W;
    wire [FEE_SCALE_W-1:0] scaled_fee=FEE_SCALE_W'(native_fee)<<PRICE_FRAC;
    wire [PNL_W-2:0] bounded_fee=scaled_fee[PNL_W-2:0];
    wire fee_fits=scaled_fee==FEE_SCALE_W'(bounded_fee);
    wire association=native_ticket==front.ticket && native_side==front.sell;
    // Native errors retain their original code. Code 7 marks a broken
    // association or a fee above the ledger's representable positive range.
    wire [2:0] upstream_gate=!association ? 3'd7 : native_status!=0 ? native_status :
                             !fee_fits ? 3'd7 : 3'd0;

    position_basis_ledger #(
        .BOOKS(BOOKS),.PRICE_W(32),.QTY_W(32),.POS_W(POS_W),.PNL_W(PNL_W),
        .EPOCH_W(EPOCH_W),.SEQ_W(SEQ_W),.TAG_W(16)
    ) ledger (
        .clk,.rst,.s_valid(from_native ? native_m_valid : s_valid && !fill),.s_ready(ledger_ready),
        .s_op(from_native ? `PB_FILL : s_op),.s_book(from_native ? front.book : s_book),
        .s_epoch(from_native ? front.epoch : s_epoch),
        .s_sequence(from_native ? front.sequence_id : s_sequence),
        .s_tag(from_native ? front.tag : s_tag),
        .s_price(from_native ? front.price : s_price),
        .s_quantity(from_native ? front.quantity : s_quantity),
        .s_sell(from_native ? front.sell : s_sell),
        .s_fee(from_native ? $signed(PNL_W'(scaled_fee)) : $signed(PNL_W'(0))),
        .s_native_status(from_native ? upstream_gate : control_fields ? 3'd7 : 3'd0),
        .s_seed(from_native ? STATE_W'(front.bad_seed) : s_seed),
        .m_valid,.m_ready,.m_op,.m_native_status,.m_status,.m_book,.m_epoch,.m_next_sequence,.m_tag,
        .m_active,.m_exhausted,.m_state,.m_released,.m_opened,.m_realized_delta,.m_unrealized,.m_net
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            {used,write_slot,read_slot,next_ticket}<='0;
        end else begin
            if (pushed) begin
                trades[write_slot]<=incoming;
                write_slot<=!write_slot;
                next_ticket<=next_ticket+1'b1;
            end
            if (popped)
                read_slot<=!read_slot;
            if (pushed!=popped)
                used<=pushed ? used+1'b1 : used-1'b1;
        end
    end

    wire unused_outstanding=|native_outstanding;
    initial begin
        if (PRICE_FRAC<0 || PRICE_FRAC>31 || POS_W<32 || PNL_W<2)
            $fatal(1,"unsupported native settlement geometry");
    end
endmodule

`default_nettype wire
