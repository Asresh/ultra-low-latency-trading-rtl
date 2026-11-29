`timescale 1ns/1ps
`default_nettype none

// Preserve the original standalone cutover interface.
module mold_snapshot_cutover #(
    parameter integer SLOTS = 3,
    parameter integer EPOCH_W = 16,
    parameter integer WAIT_W = 16,
    parameter integer MAX_ROWS = 16,
    parameter integer DELTAS = 8,
    localparam integer KEY_W = $clog2(SLOTS+1),
    localparam integer COUNT_W = $clog2(MAX_ROWS+2),
    localparam integer OCC_W = $clog2(DELTAS+1)
) (
    input wire clk, rst,

    input wire begin_valid,
    output wire begin_ready,
    input wire [31:0] begin_id,
    input wire [KEY_W-1:0] begin_slot,
    input wire [EPOCH_W-1:0] begin_expected_epoch,
    input wire [79:0] begin_session,
    input wire [63:0] begin_sequence,
    input wire [COUNT_W-1:0] begin_rows,
    input wire [31:0] begin_crc,
    input wire begin_force,
    input wire [WAIT_W-1:0] begin_spacing,

    input wire row_valid,
    output wire row_ready,
    input wire [31:0] row_id,
    input wire [127:0] row_word,
    input wire row_last,

    output wire restore_valid,
    input wire restore_ready,
    output wire [1:0] restore_kind,
    output wire [31:0] restore_id,
    output wire [KEY_W-1:0] restore_slot,
    output wire [EPOCH_W-1:0] restore_epoch,
    output wire [63:0] restore_sequence,
    output wire [COUNT_W-1:0] restore_count, restore_index,
    output wire [31:0] restore_crc,
    output wire [127:0] restore_word,

    input wire prepared_valid,
    output wire prepared_ready,
    input wire [31:0] prepared_id,
    input wire prepared_ok,

    output wire cfg_valid,
    input wire cfg_ready,
    output wire [KEY_W-1:0] cfg_slot,
    output wire [EPOCH_W-1:0] cfg_expected_epoch,
    output wire cfg_enable, cfg_force,
    output wire [79:0] cfg_session,
    output wire [63:0] cfg_sequence,
    output wire [WAIT_W-1:0] cfg_request_spacing,

    input wire ack_valid,
    output wire ack_ready,
    input wire [1:0] ack_status,
    input wire [KEY_W-1:0] ack_slot,
    input wire [EPOCH_W-1:0] ack_epoch,
    input wire ack_active,

    input wire s_valid,
    output wire s_ready,
    input wire [KEY_W-1:0] s_slot,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [587:0] s_data,
    output wire m_valid,
    input wire m_ready,
    output wire [KEY_W-1:0] m_slot,
    output wire [EPOCH_W-1:0] m_epoch,
    output wire [587:0] m_data,

    output wire done_valid,
    input wire done_ready,
    output logic [31:0] done_id,
    output logic [KEY_W-1:0] done_slot,
    output logic [3:0] done_status,
    output logic [EPOCH_W-1:0] done_native_epoch,
    output logic done_native_installed, done_book_committed,
    output logic [OCC_W-1:0] done_buffered,
    output logic [31:0] done_actual_crc,

    input wire [KEY_W-1:0] monitor_slot,
    output wire monitor_valid, monitor_known, monitor_quarantined,
    output wire [EPOCH_W-1:0] monitor_epoch,
    output wire [63:0] monitor_sequence,
    output wire [31:0] monitor_stale, monitor_gap, monitor_delivered, monitor_buffered,
    output wire [31:0] invalid_slots,
    output wire [3:0] phase,
    output wire scope_gap,
    output wire [OCC_W-1:0] delta_used,
    output wire [63:0] candidate_sequence,
    output logic [31:0] foreign_rows, foreign_prepares, committed_books, failed_cutovers
);
    /* verilator lint_off UNUSEDSIGNAL */
    wire [SLOTS-1:0] route_fenced, route_quarantined;
    /* verilator lint_on UNUSEDSIGNAL */

    mold_snapshot_cutover_core #(
        .SLOTS(SLOTS), .EPOCH_W(EPOCH_W), .WAIT_W(WAIT_W), .MAX_ROWS(MAX_ROWS), .DELTAS(DELTAS)
    ) implementation (.*);
endmodule

`default_nettype wire
