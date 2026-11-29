`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Convert definitive, paired drop-copy fills and busts into namespace
// balances. Lifecycle identity ignores evidence epoch so replay across a
// restart cannot apply an old execution again while its record is retained.
module drop_copy_settlement #(
    parameter integer NAMESPACES=3,
    parameter integer SLOTS=12,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(SLOTS+1),
    localparam integer POS_W=25+COUNT_W,
    localparam integer CASH_W=57+COUNT_W
) (
    input wire clk,
    input wire rst,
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
    output logic [3:0] m_outcome,
    output logic [NS_W-1:0] m_namespace,
    output logic [`DC_KEY_W-1:0] m_key,
    output logic [15:0] m_epoch,
    output logic [1:0] m_state,
    output logic signed [POS_W-1:0] m_position,
    output logic signed [CASH_W-1:0] m_cash,
    output logic [COUNT_W-1:0] m_open,
    output wire [NAMESPACES*POS_W-1:0] position,
    output wire [NAMESPACES*CASH_W-1:0] cash,
    output wire [NAMESPACES*COUNT_W-1:0] open_count,
    output wire [NAMESPACES*16-1:0] active_epochs,
    output wire [COUNT_W-1:0] occupied_count
);
    wire [146:0] unused_checkpoint;
    wire [NAMESPACES*COUNT_W-1:0] unused_deferred_bust_count;
    wire unused_checkpoint_ok;
    drop_copy_settlement_core #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS)) core (
        .checkpoint_index(COUNT_W'(0)),.checkpoint_epoch(1'b0),.checkpoint_load(1'b0),
        .checkpoint_input(147'd0),.checkpoint_output(unused_checkpoint),
        .checkpoint_ok(unused_checkpoint_ok),.deferred_bust_count(unused_deferred_bust_count),.*
    );
endmodule

`default_nettype wire
