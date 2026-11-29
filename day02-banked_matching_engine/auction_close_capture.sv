`timescale 1ns/1ps
`default_nettype none
`include "auction_codes.svh"
`include "auction_bank_codes.svh"

// Audit one scheduled close without taking ownership of its published stream.
// Rows remain available after completion, including the checked prefix on error.
module auction_close_capture #(
    parameter integer BANKS = 3,
    parameter integer AUCTION_PRICES = 16,
    parameter integer AUCTION_SLOTS = 16,
    parameter integer RESERVE_PRICES = 12,
    parameter integer RESERVE_SLOTS = 12,
    parameter integer QTY_W = 16,
    parameter integer OWNER_W = 8,
    parameter integer EPOCH_W = 16,
    parameter integer TAG_W = 16,
    parameter integer SEQ_W = 16,
    localparam integer BANK_W = $clog2(BANKS+1),
    localparam integer APRICE_W = $clog2(AUCTION_PRICES+1),
    localparam integer AID_W = $clog2(AUCTION_SLOTS+1),
    localparam integer ASUM_W = QTY_W+AID_W,
    localparam integer RPRICE_W = $clog2(RESERVE_PRICES+1),
    localparam integer RID_W = $clog2(RESERVE_SLOTS+1),
    localparam integer RECORD_W = 1+RID_W+RPRICE_W+QTY_W+OWNER_W,
    localparam integer EVENT_W = 13+EPOCH_W+TAG_W+5*AID_W+2*OWNER_W+APRICE_W+3*ASUM_W
) (
    input wire clk, rst,
    input wire arm,
    input wire [BANK_W-1:0] bank,
    input wire [EPOCH_W-1:0] epoch,
    input wire [TAG_W-1:0] tag,
    input wire [31:0] wait_cycles,
    input wire transfer,
    input wire [BANK_W-1:0] event_bank,
    input wire [SEQ_W-1:0] event_command, event_sequence,
    input wire event_scheduled,
    input wire [1:0] event_wrapper,
    input wire [EVENT_W-1:0] event_data,
    output logic done,
    output logic [1:0] status,
    output logic [SEQ_W-1:0] close_command, last_sequence,
    output logic [APRICE_W-1:0] clearing_price,
    output logic [ASUM_W-1:0] paired_quantity,
    output logic [AID_W-1:0] trade_count, expire_count,
    output logic [RID_W-1:0] carry_count,
    input wire [RID_W-1:0] row_index,
    output wire [RECORD_W-1:0] row_data,
    output wire row_valid,
    input wire [RID_W-1:0] audit_index,
    output wire [RECORD_W-1:0] audit_data,
    output wire audit_valid
);
    localparam logic [1:0] CLEAN=0, TIMEOUT=1, BAD_TRACE=2, UNREPRESENTABLE=3;
    localparam integer ROW_ADDR_W = RESERVE_SLOTS > 1 ? $clog2(RESERVE_SLOTS) : 1;
    localparam integer ID_ADDR_W = AUCTION_SLOTS > 1 ? $clog2(AUCTION_SLOTS) : 1;
    typedef struct packed {
        logic [3:0] kind, reason;
        logic last;
        logic [EPOCH_W-1:0] epoch;
        logic [TAG_W-1:0] tag;
        logic [AID_W-1:0] first, second;
        logic [OWNER_W-1:0] first_owner, second_owner;
        logic side, market, carry, half_price;
        logic [APRICE_W-1:0] price;
        logic [ASUM_W-1:0] quantity, buys, sells;
        logic [AID_W-1:0] count, carried, expired;
    } result_t;
    result_t beat;
    assign beat = event_data;

    logic watching, saw_clearing, residual_phase;
    logic [BANK_W-1:0] selected_bank;
    logic [EPOCH_W-1:0] selected_epoch;
    logic [TAG_W-1:0] selected_tag;
    logic [31:0] remaining;
    logic limited;
    logic [AID_W-1:0] initial_count, observed_carries;
    logic [AUCTION_SLOTS-1:0] residual_ids;
    logic [ASUM_W-1:0] traded_quantity;
    logic [RECORD_W-1:0] archive [0:RESERVE_SLOTS-1];

    wire selected = transfer && event_scheduled && event_bank == selected_bank;
    wire identity = beat.epoch == selected_epoch && beat.tag == selected_tag;
    wire clean_header = beat.kind == `AU_EV_CLEARING && !beat.last &&
                        int'(beat.price) < AUCTION_PRICES &&
                        int'(beat.count) <= AUCTION_SLOTS &&
                        beat.quantity == (beat.buys < beat.sells ? beat.buys : beat.sells);
    wire continuous = identity && event_command == close_command &&
                      event_sequence == last_sequence + 1'b1;
    wire healthy = event_wrapper == `AB_ADMITTED && beat.reason == `AU_ERR_NONE &&
                   (beat.kind == `AU_EV_TRADE || beat.second_owner == 0) &&
                   (beat.kind == `AU_EV_CLEARING || !beat.half_price);
    wire id_ok = int'(beat.first) < AUCTION_SLOTS;
    wire [ID_ADDR_W-1:0] id_addr = id_ok ? ID_ADDR_W'(beat.first) : '0;
    wire quantity_ok = beat.quantity != 0 && (beat.quantity >> QTY_W) == 0;
    wire [ASUM_W:0] quantity_sum = {1'b0,traded_quantity} + {1'b0,beat.quantity};
    wire [AID_W:0] residual_count = {1'b0,observed_carries} + {1'b0,expire_count};
    wire trade_ok = !beat.last && !residual_phase && id_ok &&
                    int'(beat.second) < AUCTION_SLOTS && beat.first != beat.second &&
                    quantity_ok && beat.price == clearing_price &&
                    trade_count < initial_count && quantity_sum <= {1'b0,paired_quantity};
    wire residue_kind = beat.kind == `AU_EV_CARRY;
    wire residue_ok = !beat.last && id_ok && !residual_ids[id_addr] && quantity_ok &&
                      residual_count < {1'b0,initial_count} &&
                      (residue_kind ? beat.carry && !beat.market && int'(beat.price) < AUCTION_PRICES :
                                      !beat.carry && (beat.market ? beat.price == 0 :
                                                                  int'(beat.price) < AUCTION_PRICES));
    wire fits = int'(beat.first) < RESERVE_SLOTS && int'(beat.price) < RESERVE_PRICES &&
                carry_count < RID_W'(RESERVE_SLOTS);
    wire terminal_ok = beat.last && beat.kind == `AU_EV_DONE && beat.price == clearing_price &&
                       beat.quantity == paired_quantity && traded_quantity == paired_quantity &&
                       beat.count == trade_count && beat.carried == observed_carries &&
                       beat.expired == expire_count;
    wire row_write = watching && saw_clearing && selected && continuous && healthy &&
                     residue_kind && residue_ok && fits;

    assign row_valid = !rst && row_index < carry_count;
    assign audit_valid = !rst && audit_index < carry_count;
    assign row_data = row_valid ? archive[ROW_ADDR_W'(row_index)] : '0;
    assign audit_data = audit_valid ? archive[ROW_ADDR_W'(audit_index)] : '0;

    always_ff @(posedge clk) begin
        if (row_write)
            archive[ROW_ADDR_W'(carry_count)] <= {
                beat.side, RID_W'(beat.first), RPRICE_W'(beat.price), QTY_W'(beat.quantity), beat.first_owner
            };
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {watching,saw_clearing,residual_phase,limited,done} <= '0;
            {selected_bank,selected_epoch,selected_tag,remaining} <= '0;
            {close_command,last_sequence,clearing_price,paired_quantity} <= '0;
            {initial_count,observed_carries,trade_count,expire_count,carry_count} <= '0;
            {residual_ids,traded_quantity} <= '0;
            status <= CLEAN;
        end else begin
            done <= 0;
            if (arm) begin
                watching <= 1;
                {saw_clearing,residual_phase} <= '0;
                {selected_bank,selected_epoch,selected_tag} <= {bank,epoch,tag};
                {limited,remaining} <= {wait_cycles != 0,wait_cycles};
                {close_command,last_sequence,clearing_price,paired_quantity} <= '0;
                {initial_count,observed_carries,trade_count,expire_count,carry_count} <= '0;
                {residual_ids,traded_quantity} <= '0;
                status <= CLEAN;
            end else if (watching) begin
                if (limited && remaining != 0)
                    remaining <= remaining - 1'b1;
                if (limited && remaining == 0) begin
                    watching <= 0;
                    done <= 1;
                    if (status == CLEAN)
                        status <= TIMEOUT;
                end else if (selected && (saw_clearing || identity)) begin
                    if (!saw_clearing) begin
                        if (healthy && clean_header) begin
                            saw_clearing <= 1;
                            {close_command,last_sequence} <= {event_command,event_sequence};
                            {clearing_price,paired_quantity,initial_count} <= {beat.price,beat.quantity,beat.count};
                        end else begin
                            watching <= 0;
                            done <= 1;
                            status <= BAD_TRACE;
                        end
                    end else begin
                        last_sequence <= event_sequence;
                        if (!continuous || !healthy)
                            status <= BAD_TRACE;
                        if (beat.last || beat.kind == `AU_EV_DONE) begin
                            watching <= 0;
                            done <= 1;
                            if (!continuous || !healthy || !terminal_ok)
                                status <= BAD_TRACE;
                        end else if (continuous && healthy) begin
                            case (beat.kind)
                                `AU_EV_TRADE: if (trade_ok) begin
                                    trade_count <= trade_count + 1'b1;
                                    traded_quantity <= ASUM_W'(quantity_sum);
                                end else
                                    status <= BAD_TRACE;
                                `AU_EV_CARRY, `AU_EV_EXPIRE: if (residue_ok) begin
                                    residual_phase <= 1;
                                    residual_ids[id_addr] <= 1;
                                    if (residue_kind) begin
                                        observed_carries <= observed_carries + 1'b1;
                                        if (fits)
                                            carry_count <= carry_count + 1'b1;
                                        else if (status == CLEAN)
                                            status <= UNREPRESENTABLE;
                                    end else
                                        expire_count <= expire_count + 1'b1;
                                end else
                                    status <= BAD_TRACE;
                                default: status <= BAD_TRACE;
                            endcase
                        end
                    end
                end
            end
        end
    end
endmodule

`default_nettype wire
