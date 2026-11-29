`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Optional acknowledged, ordinal-tagged ingress for the native partitions.
module drop_copy_ordered_partitions #(
    parameter integer NAMESPACES=3, DEPTH=4, GENERATION_W=16, SEQUENCE_W=48,
    parameter integer SETS=4, WAIT_CYCLES=24, HISTORY_CYCLES=40,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(2*SETS+1),
    localparam integer STREAMS=2*NAMESPACES,
    localparam integer EVIDENCE_W=`DC_KEY_W+`DC_PAYLOAD_W,
    localparam integer REPORT_W=4+NS_W+GENERATION_W+2*SEQUENCE_W+2*EVIDENCE_W
)(
    input wire clk,rst,
    input wire [1:0] s_valid,
    output wire [1:0] s_ready,
    input wire [2*NS_W-1:0] s_namespaces,
    input wire [2*GENERATION_W-1:0] s_generations,
    input wire [2*SEQUENCE_W-1:0] s_sequences,
    input wire [2*`DC_KEY_W-1:0] s_keys,
    input wire [2*`DC_PAYLOAD_W-1:0] s_payloads,

    output wire [1:0] report_valid,
    input wire [1:0] report_ready,
    output wire [2*REPORT_W-1:0] report_words,
    input wire c_valid,
    output wire c_ready,
    input wire [NS_W-1:0] c_namespace,
    input wire c_source,
    input wire [GENERATION_W-1:0] c_expected_generation,c_new_generation,
    input wire [SEQUENCE_W-1:0] c_start,
    input wire [15:0] c_tag,
    output wire ctl_valid,
    input wire ctl_ready,
    output wire [2:0] ctl_status,
    output wire [NS_W-1:0] ctl_namespace,
    output wire ctl_source,
    output wire [15:0] ctl_tag,
    output wire [GENERATION_W-1:0] ctl_generation,
    output wire [SEQUENCE_W-1:0] ctl_next,ctl_earliest,

    output wire [STREAMS-1:0] quarantined,replay_required,
    output wire [STREAMS*GENERATION_W-1:0] generations,
    output wire [STREAMS*SEQUENCE_W-1:0] committed_next,socket_next,required_start,

    input wire s_epoch_valid,
    output wire s_epoch_ready,
    input wire [NS_W-1:0] s_epoch_namespace,
    input wire [15:0] s_new_epoch,
    output wire m_valid,
    input wire m_ready,
    output wire [NS_W-1:0] m_namespace,
    output wire [3:0] m_status,
    output wire [1:0] m_source,
    output wire [`DC_KEY_W-1:0] m_key,
    output wire [`DC_PAYLOAD_W-1:0] m_expected,m_observed,
    output wire [3:0] m_diff,
    output wire [31:0] m_age,bad_namespace_count,
    output wire [COUNT_W-1:0] m_flushed,
    output wire [NAMESPACES*16-1:0] active_epochs,
    output wire [NAMESPACES*COUNT_W-1:0] pending_counts,
    output wire [NAMESPACES*320-1:0] namespace_metrics,
    output wire [NAMESPACES-1:0] namespace_incidents
);
    wire [1:0] o_valid,o_ready;
    wire [2*NS_W-1:0] o_namespaces;
    wire [2*`DC_KEY_W-1:0] o_keys;
    wire [2*`DC_PAYLOAD_W-1:0] o_payloads;
    drop_copy_evidence_gate #(
        .NAMESPACES(NAMESPACES),.DEPTH(DEPTH),.GENERATION_W(GENERATION_W),.SEQUENCE_W(SEQUENCE_W)
    ) orders (.*);
    drop_copy_partitions #(
        .NAMESPACES(NAMESPACES),.SETS(SETS),.WAIT_CYCLES(WAIT_CYCLES),.HISTORY_CYCLES(HISTORY_CYCLES)
    ) partitions (
        .s_primary_valid(o_valid[0]),.s_primary_ready(o_ready[0]),.s_primary_namespace(o_namespaces[0+:NS_W]),
        .s_primary_key(o_keys[0+:`DC_KEY_W]),.s_primary_payload(o_payloads[0+:`DC_PAYLOAD_W]),
        .s_copy_valid(o_valid[1]),.s_copy_ready(o_ready[1]),.s_copy_namespace(o_namespaces[NS_W+:NS_W]),
        .s_copy_key(o_keys[`DC_KEY_W+:`DC_KEY_W]),.s_copy_payload(o_payloads[`DC_PAYLOAD_W+:`DC_PAYLOAD_W]),.*
    );
endmodule

`default_nettype wire
