`timescale 1ns/1ps
`default_nettype none

// Native OUCH core with an explicit recovery-control plane for CMD_RETRY.
module ouch_certified_session #(
    parameter integer ORDER_SLOTS = 8,
    parameter integer TX_HEARTBEAT_TICKS = 1_000,
    parameter integer RX_TIMEOUT_TICKS = 5_000,
    parameter integer REPLAY_HISTORY_DEPTH = 5,
    parameter integer SOCKET_EPOCH_BITS = 32
) (
    input wire clk,
    input wire rst,
    input wire transport_up,
    input wire time_tick,
    input wire kill_req,
    output wire kill_latched,
    output wire close_transport,
    input wire s_login_valid,
    output wire s_login_ready,
    input ouch_wire_pkg::login_t s_login,
    input wire s_logout_valid,
    output wire s_logout_ready,
    input wire s_cmd_valid,
    output wire s_cmd_ready,
    input ouch_wire_pkg::command_t s_cmd,
    input wire s_rx_valid,
    output wire s_rx_ready,
    input wire [63:0] s_rx_data,
    input wire [7:0] s_rx_keep,
    output wire m_tx_valid,
    input wire m_tx_ready,
    output wire [63:0] m_tx_data,
    output wire [7:0] m_tx_keep,
    output wire m_tx_last,
    output wire m_notice_valid,
    input wire m_notice_ready,
    output ouch_wire_pkg::notice_t m_notice,
    input wire [7:0] query_slot,
    output ouch_wire_pkg::slot_view_t query_view,
    output ouch_wire_pkg::metrics_t metrics,
    output ouch_wire_pkg::session_state_t session_state,
    output ouch_wire_pkg::status_t last_fault,
    output wire [79:0] session_id,
    output wire [63:0] next_sequence,
    output wire replaying,
    output wire market_open,
    output wire [31:0] highest_order_ref,
    output wire [7:0] live_count,
    output wire [7:0] pending_count,

    input wire manifest_valid,
    output wire manifest_ready,
    input ouch_wire_pkg::manifest_request_t manifest_request,
    output wire manifest_result_valid,
    input wire manifest_result_ready,
    output ouch_wire_pkg::manifest_result_t manifest_result,
    output wire [31:0] socket_epoch,
    output wire epoch_exhausted,
    output wire manifest_live,
    output wire [63:0] last_manifest_id,
    output wire [ORDER_SLOTS-1:0] spent_mask,
    output wire retry_enqueued
);
    import ouch_wire_pkg::*;
    wire [7:0] inspect_slot;
    order_state_t inspected;
    status_t retry_policy_status;
    wire unused_can_export, unused_can_import;
    checkpoint_meta_t unused_meta;
    wire attach_ready = session_state == S_ACTIVE && !replaying && !close_transport;

    ouch_retry_manifest #(.ORDER_SLOTS(ORDER_SLOTS),.SOCKET_EPOCH_BITS(SOCKET_EPOCH_BITS)) policy (
        .attach_ready,.cmd_valid(s_cmd_valid),.cmd(s_cmd),.*
    );
    ouch_session_engine #(
        .ORDER_SLOTS(ORDER_SLOTS),.TX_HEARTBEAT_TICKS(TX_HEARTBEAT_TICKS),
        .RX_TIMEOUT_TICKS(RX_TIMEOUT_TICKS),.REPLAY_HISTORY_DEPTH(REPLAY_HISTORY_DEPTH)
    ) engine (
        .maintenance(1'b0),.archive_can_export(unused_can_export),.archive_can_import(unused_can_import),
        .archive_meta(unused_meta),
        .archive_inspect_slot(inspect_slot),.archive_inspected(inspected),
        .archive_restore_slot_valid(1'b0),.archive_restore_slot(8'd0),.archive_restore_state('0),
        .archive_restore_meta_valid(1'b0),.archive_restore_meta('0),.*
    );
endmodule

`default_nettype wire
