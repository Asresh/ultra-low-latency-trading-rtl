`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Native settlement binding for close statements. Ordinary evidence and
// settlement notices continue flowing while a statement is being reviewed.
module drop_copy_close_ledger #(
    parameter integer NAMESPACES=3,SLOTS=12,REV_W=32,ID_W=32,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(SLOTS+1),
    localparam integer POS_W=25+COUNT_W,
    localparam integer CASH_W=57+COUNT_W,
    localparam integer ROW_W=16+POS_W+CASH_W+COUNT_W
) (
    input wire clk,rst,
    input wire capture_enable,
    input wire partition_busy,
    input wire [NAMESPACES-1:0] partition_incidents,
    input wire [NAMESPACES*16-1:0] partition_epochs,
    input wire s_valid,
    output wire s_ready,
    input wire [NS_W-1:0] s_namespace,
    input wire [3:0] s_status,
    input wire [1:0] s_source,
    input wire [`DC_KEY_W-1:0] s_key,
    input wire [`DC_PAYLOAD_W-1:0] s_expected,s_observed,
    input wire [3:0] s_diff,
    output wire m_valid,
    input wire m_ready,
    output wire [3:0] m_outcome,
    output wire [NS_W-1:0] m_namespace,
    output wire [`DC_KEY_W-1:0] m_key,
    output wire [15:0] m_epoch,
    output wire [1:0] m_state,
    output wire signed [POS_W-1:0] m_position,
    output wire signed [CASH_W-1:0] m_cash,
    output wire [COUNT_W-1:0] m_open,
    output wire [NAMESPACES*16-1:0] ledger_epochs,
    output wire [NAMESPACES*POS_W-1:0] ledger_positions,
    output wire [NAMESPACES*CASH_W-1:0] ledger_cash,
    output wire [NAMESPACES*COUNT_W-1:0] ledger_open,deferred_bust_count,
    output logic [REV_W-1:0] ledger_revision,
    output wire ledger_quiescent,
    output logic projection_fault,

    input wire request_valid,
    output wire request_ready,
    input wire [ID_W-1:0] request_id,
    input wire [REV_W-1:0] request_revision,
    input wire row_valid,
    output wire row_ready,
    input wire [ID_W-1:0] row_id,
    input wire [NS_W-1:0] row_namespace,
    input wire [15:0] row_epoch,
    input wire signed [POS_W-1:0] row_position,
    input wire signed [CASH_W-1:0] row_cash,
    input wire [COUNT_W-1:0] row_open,
    input wire seal_valid,
    output wire seal_ready,
    input wire [ID_W-1:0] seal_id,
    input wire seal_abort,
    output wire detail_valid,
    input wire detail_ready,
    output wire [ID_W-1:0] detail_id,
    output wire [NS_W-1:0] detail_namespace,
    output wire [ROW_W-1:0] detail_native,detail_statement,
    output wire signed [POS_W:0] detail_position_delta,
    output wire signed [CASH_W:0] detail_cash_delta,
    output wire [3:0] detail_diff,
    output wire detail_last,
    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output wire [REV_W-1:0] done_revision,
    output wire [3:0] done_status,
    output wire [NAMESPACES-1:0] done_seen,done_discrepant,
    output wire close_authorized
);
    wire [COUNT_W-1:0] unused_occupied;
    wire [146:0] unused_checkpoint;
    wire unused_checkpoint_ok;
    wire incoming=s_valid && s_ready;
    wire relevant=s_status==`DC_MATCH || s_status==`DC_RESTART;
    wire bad_diagnostic=s_status==`DC_STALE_EPOCH || s_status==`DC_BAD_EVENT ||
                        s_status==`DC_BAD_RESTART || s_status==`DC_BAD_NAMESPACE;
    wire bad_posting=m_valid && m_outcome>=4'd5 && m_outcome<=4'd8;

    assign ledger_quiescent=!rst && capture_enable && !partition_busy && !s_valid && !m_valid &&
                            partition_incidents=='0 && !projection_fault && deferred_bust_count=='0 &&
                            partition_epochs==ledger_epochs;

    always_ff @(posedge clk) begin
        if(rst) begin
            ledger_revision<='0;
            projection_fault<=0;
        end else begin
            if(incoming && relevant && !(&ledger_revision))
                ledger_revision<=ledger_revision+1'b1;
            if((incoming && bad_diagnostic) || bad_posting)
                projection_fault<=1;
        end
    end

    drop_copy_settlement_core #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS)) ledger (
        .clk,.rst,.s_valid,.s_ready,.s_namespace,.s_status,.s_source,.s_key,.s_expected,.s_observed,.s_diff,
        .m_valid,.m_ready,.m_outcome,.m_namespace,.m_key,.m_epoch,.m_state,.m_position,.m_cash,.m_open,
        .position(ledger_positions),.cash(ledger_cash),.open_count(ledger_open),.active_epochs(ledger_epochs),
        .deferred_bust_count,.occupied_count(unused_occupied),
        .checkpoint_index(COUNT_W'(0)),.checkpoint_epoch(1'b0),.checkpoint_load(1'b0),
        .checkpoint_input(147'd0),.checkpoint_output(unused_checkpoint),.checkpoint_ok(unused_checkpoint_ok)
    );

    drop_copy_close_statement #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS),.REV_W(REV_W),.ID_W(ID_W)) comparison (.*);
endmodule

`default_nettype wire
