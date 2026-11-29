`timescale 1ns/1ps
`default_nettype none

module quote_venue_epoch_selector #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    parameter integer PRICE_W=20,
    parameter integer QTY_W=14,
    parameter integer TIME_W=16,
    parameter integer SEQ_W=12,
    parameter integer TAG_W=16,
    parameter integer EPOCH_W=8,
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1),
    localparam integer RECORD_W=2*(PRICE_W+QTY_W)+TIME_W+SEQ_W
) (
    input wire clk,rst,
    input wire [TIME_W-1:0] now_tick,

    input wire cmd_valid,
    output wire cmd_ready,
    input wire [2:0] cmd_op,
    input wire [VENUE_W-1:0] cmd_venue,
    input wire [INST_W-1:0] cmd_instrument,
    input wire [TAG_W-1:0] cmd_tag,
    input wire [EPOCH_W-1:0] cmd_epoch,
    input wire [SEQ_W-1:0] cmd_sequence,
    input wire cmd_present,
    input wire [PRICE_W-1:0] cmd_bid_price,cmd_ask_price,
    input wire [QTY_W-1:0] cmd_bid_qty,cmd_ask_qty,
    input wire [31:0] cmd_crc,

    output wire ack_valid,
    input wire ack_ready,
    output wire [TAG_W-1:0] ack_tag,
    output wire [3:0] ack_code,
    output wire [VENUE_W-1:0] ack_venue,
    output wire [EPOCH_W-1:0] ack_epoch,
    output wire [SEQ_W-1:0] ack_expected,
    output wire [INST_W-1:0] ack_rows,
    output wire [VENUES-1:0] venue_healthy,
    output wire [VENUES*EPOCH_W-1:0] venue_epochs,

    input wire query_valid,
    output wire query_ready,
    input wire [INST_W-1:0] query_instrument,
    input wire [TIME_W-1:0] query_max_age,
    input wire [TAG_W-1:0] query_tag,
    output wire result_valid,
    input wire result_ready,
    output wire [TAG_W-1:0] result_tag,
    output wire [3:0] result_code,
    output wire [2:0] result_state,
    output wire [TIME_W-1:0] result_tick,
    output wire [VENUES-1:0] result_active,result_stale,
    output wire result_bid_valid,result_ask_valid,
    output wire [VENUE_W-1:0] result_bid_venue,result_ask_venue,
    output wire [PRICE_W-1:0] result_bid_price,result_ask_price,
    output wire [QTY_W-1:0] result_bid_qty,result_ask_qty,
    output wire [TIME_W-1:0] result_bid_age,result_ask_age,
    output wire [SEQ_W-1:0] result_bid_sequence,result_ask_sequence,
    output wire signed [PRICE_W:0] result_spread,
    output logic [VENUES-1:0] result_venue_healthy,
    output logic [VENUES*EPOCH_W-1:0] result_venue_epochs
);
    wire [VENUES-1:0] read_enabled,read_present;
    wire [VENUES*RECORD_W-1:0] read_records;

    quote_venue_epoch_store #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),
        .QTY_W(QTY_W),.TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.EPOCH_W(EPOCH_W))
    store (.read_instrument(query_instrument),.*);

    quote_bbo #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),.QTY_W(QTY_W),
        .TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.INST_W(INST_W),.VENUE_W(VENUE_W))
    rank (.*);

    logic status_valid;
    logic [VENUES-1:0] status_health;
    logic [VENUES*EPOCH_W-1:0] status_epoch;

    // Extend the existing two elastic query stages with the provenance
    // sampled at the same edge as their quote state.
    always_ff @(posedge clk) begin
        if (rst) begin
            status_valid<=0;
            {status_health,status_epoch,result_venue_healthy,result_venue_epochs}<='0;
        end else begin
            if (query_ready) begin
                status_valid<=query_valid;
                if (query_valid)
                    {status_health,status_epoch}<={venue_healthy,venue_epochs};
            end
            if ((!result_valid || result_ready) && status_valid)
                {result_venue_healthy,result_venue_epochs}<={status_health,status_epoch};
        end
    end

`ifdef FORMAL_VENUE_EPOCH
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized<=1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(result_valid && !result_ready))
                assert(result_valid && $stable({result_venue_healthy,result_venue_epochs}));
        end
    end
`endif
endmodule

`default_nettype wire
