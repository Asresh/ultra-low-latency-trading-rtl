`timescale 1ns/1ps
`default_nettype none

// Native redundant MoldUDP/ITCH with shared order and reference-data sequencing.
module reference_snapshot_market_book #(
    parameter integer SLOTS = 3,
    parameter integer PACKET_BYTES = 256,
    parameter integer MESSAGE_BYTES = 64,
    parameter integer BLOCKS = 16,
    parameter integer WINDOW = 8,
    parameter integer GAP_TICKS = 32,
    parameter integer REQUEST_MAX = 8,
    parameter integer EPOCH_W = 16,
    parameter integer WAIT_W = 16,
    parameter integer ORDERS = 8,
    parameter integer MAX_ROWS = 2*ORDERS,
    parameter integer DELTAS = 8,
    parameter logic [16*SLOTS-1:0] MAX_REQUESTS_PER_HEAD = '0,
    parameter logic [4*SLOTS-1:0] RETRY_BACKOFF_SHIFT = '0,
    parameter integer REFERENCE_ENTRIES = 8,
    parameter logic [SLOTS-1:0] REFERENCE_FILTER_SLOTS = '0,
    parameter logic [16*SLOTS*REFERENCE_ENTRIES-1:0] REFERENCE_LOCATES = '0,
    parameter bit ENABLE_REFERENCE_DATA = 1,
    localparam integer KEY_W = $clog2(SLOTS+1),
    localparam integer SLOT_W = SLOTS > 1 ? $clog2(SLOTS) : 1,
    localparam integer COUNT_W = $clog2(MAX_ROWS+2),
    localparam integer OCC_W = $clog2(DELTAS+1),
    localparam integer SIZE_W = $clog2(ORDERS+1),
    localparam integer TOTAL_W = 32+$clog2(ORDERS)
) (
    input wire clk, rst,
    input wire publish_enable,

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

    output wire done_valid,
    input wire done_ready,
    output wire [31:0] done_id,
    output wire [KEY_W-1:0] done_slot,
    output wire [3:0] done_status,
    output wire [EPOCH_W-1:0] done_native_epoch,
    output wire done_native_installed, done_book_committed,
    output wire [OCC_W-1:0] done_buffered,
    output wire [31:0] done_actual_crc,

    input wire [1:0] feed_valid,
    output wire [1:0] feed_ready,
    input wire [127:0] feed_data,
    input wire [15:0] feed_keep,
    input wire [1:0] feed_first, feed_last,
    input wire [2*KEY_W-1:0] feed_slots,
    output wire request_valid,
    input wire request_ready,
    output wire [SLOT_W-1:0] request_slot,
    output wire [EPOCH_W-1:0] request_epoch,
    output wire [159:0] request_data,

    output wire [SLOTS-1:0] route_fenced, route_quarantined, book_available, book_faulted,
    output wire [3:0] cutover_phase,
    output wire scope_gap,
    output wire [OCC_W-1:0] delta_used,
    output wire stage_active,
    output wire [2:0] stage_error,
    output wire [31:0] unexpected_restore,

    output wire receipt_valid,
    input wire receipt_ready,
    output wire [3:0] receipt_status,
    output wire [KEY_W-1:0] receipt_slot,
    output wire [EPOCH_W-1:0] receipt_epoch,
    output wire [63:0] receipt_sequence, receipt_reference,
    output wire [7:0] receipt_type,
    output wire [31:0] receipt_remaining,

    input wire lookup_valid,
    output wire lookup_ready,
    input wire [31:0] lookup_tag,
    input wire [KEY_W-1:0] lookup_slot,
    input wire lookup_level,
    input wire [63:0] lookup_reference,
    input wire [15:0] lookup_locate,
    input wire [7:0] lookup_side,
    output wire query_valid,
    input wire query_ready,
    output wire [31:0] query_tag,
    output wire [KEY_W-1:0] query_slot,
    output wire query_level,
    output wire [2:0] query_status,
    output wire [EPOCH_W-1:0] query_epoch,
    output wire [63:0] query_sequence,
    output wire [SIZE_W-1:0] query_book_size, query_order_count,
    output wire [63:0] query_reference,
    output wire [15:0] query_locate,
    output wire [7:0] query_side,
    output wire [31:0] query_price,
    output wire [TOTAL_W-1:0] query_shares,
    output wire [3:0] query_fault,
    output wire [63:0] query_fault_sequence,

    output wire [SLOTS-1:0] reference_faulted,

    input wire ref_lookup_valid,
    output wire ref_lookup_ready,
    input wire [31:0] ref_lookup_tag,
    input wire [KEY_W-1:0] ref_lookup_slot,
    input wire [EPOCH_W-1:0] ref_lookup_epoch,
    input wire [15:0] ref_lookup_locate,
    input wire [7:0] ref_lookup_market,

    output wire ref_query_valid,
    input wire ref_query_ready,
    output wire [31:0] ref_query_tag,
    output wire [KEY_W-1:0] ref_query_slot,
    output wire [15:0] ref_query_locate,
    output wire [7:0] ref_query_market,
    output wire [2:0] ref_query_status,
    output wire [EPOCH_W-1:0] ref_query_epoch,
    output wire [63:0] ref_query_next_sequence,
    output wire ref_query_regular_eligible, ref_query_day_start,
    output wire [63:0] ref_query_symbol,
    output wire [2:0] ref_query_present,
    output wire [159:0] ref_query_directory,
    output wire [47:0] ref_query_action,
    output wire [7:0] ref_query_sho,
    output wire [2:0] ref_query_halt_known, ref_query_halt_observed, ref_query_halted,
    output wire [7:0] ref_query_system, ref_query_breach,
    output wire [63:0] ref_query_system_sequence, ref_query_breach_sequence,
    output wire [63:0] ref_query_directory_sequence, ref_query_action_sequence,
    output wire [63:0] ref_query_sho_sequence,
    output wire [191:0] ref_query_halt_sequences,
    output wire [2:0] ref_query_fault,
    output wire [63:0] ref_query_fault_sequence
);
    wire cfg_valid, cfg_ready, cfg_enable, cfg_force;
    wire [KEY_W-1:0] cfg_slot, ack_slot;
    wire [EPOCH_W-1:0] cfg_expected_epoch, ack_epoch;
    wire [79:0] cfg_session;
    wire [63:0] cfg_sequence;
    wire [WAIT_W-1:0] cfg_request_spacing;
    wire ack_valid, ack_ready, ack_active;
    wire [1:0] ack_status;
    wire event_valid, event_ready;
    wire [SLOT_W-1:0] event_slot;
    wire [EPOCH_W-1:0] event_epoch;
    wire [587:0] event_data;

    /* verilator lint_off PINCONNECTEMPTY */
    multisession_market_data #(
        .SLOTS(SLOTS), .PACKET_BYTES(PACKET_BYTES), .MESSAGE_BYTES(MESSAGE_BYTES),
        .BLOCKS(BLOCKS), .WINDOW(WINDOW), .GAP_TICKS(GAP_TICKS), .REQUEST_MAX(REQUEST_MAX),
        .EPOCH_W(EPOCH_W), .WAIT_W(WAIT_W), .MAX_REQUESTS_PER_HEAD(MAX_REQUESTS_PER_HEAD),
        .RETRY_BACKOFF_SHIFT(RETRY_BACKOFF_SHIFT), .ENABLE_REFERENCE_DATA(ENABLE_REFERENCE_DATA)
    ) receiver (
        .monitor_slot({KEY_W{1'b0}}), .monitor_snapshot(1'b0), .monitor_index(4'b0),
        .monitor_valid(), .monitor_active(), .monitor_fenced(), .monitor_epoch(), .monitor_session(),
        .monitor_expected(), .monitor_high_water(), .monitor_gap(), .monitor_end(), .monitor_occupancy(),
        .monitor_statistic(), .monitor_peak(), .monitor_cooldown(), .monitor_packets(), .monitor_events(),
        .monitor_requests(), .discarded_packets(), .ack_cut_lanes(), .*
    );

    wire restore_valid, restore_ready, prepared_valid, prepared_ready, prepared_ok;
    wire [1:0] restore_kind;
    wire [31:0] restore_id, restore_crc, prepared_id;
    wire [KEY_W-1:0] restore_slot;
    wire [EPOCH_W-1:0] restore_epoch;
    wire [63:0] restore_sequence;
    wire [COUNT_W-1:0] restore_count, restore_index;
    wire [127:0] restore_word;
    wire s_valid, s_ready;
    wire [KEY_W-1:0] s_slot;
    wire [EPOCH_W-1:0] s_epoch;
    wire [587:0] s_data;
    mold_snapshot_cutover_core #(
        .SLOTS(SLOTS), .EPOCH_W(EPOCH_W), .WAIT_W(WAIT_W), .MAX_ROWS(MAX_ROWS), .DELTAS(DELTAS)
    ) cutover (
        .s_valid(event_valid), .s_ready(event_ready), .s_slot(KEY_W'(event_slot)),
        .s_epoch(event_epoch), .s_data(event_data), .m_valid(s_valid), .m_ready(s_ready),
        .m_slot(s_slot), .m_epoch(s_epoch), .m_data(s_data), .phase(cutover_phase),
        .monitor_slot({KEY_W{1'b0}}), .monitor_valid(), .monitor_known(), .monitor_quarantined(),
        .monitor_epoch(), .monitor_sequence(), .monitor_stale(), .monitor_gap(), .monitor_delivered(),
        .monitor_buffered(), .invalid_slots(), .candidate_sequence(), .foreign_rows(),
        .foreign_prepares(), .committed_books(), .failed_cutovers(), .*
    );
    /* verilator lint_on PINCONNECTEMPTY */

    mold_staged_book #(
        .SLOTS(SLOTS), .EPOCH_W(EPOCH_W), .ORDERS(ORDERS), .MAX_ROWS(MAX_ROWS),
        .ENABLE_REFERENCE_DATA(ENABLE_REFERENCE_DATA)
    )
        displayed_book (.*);
    if (ENABLE_REFERENCE_DATA) begin : g_reference
        wire [SLOTS-1:0] reference_book_available;
        for (genvar slot = 0; slot < SLOTS; slot++) begin : g_visibility
            // The displayed base is already active in DRAIN. Wait until its
            // known buffered administrative updates have reached the observer.
            assign reference_book_available[slot] = book_available[slot] &&
                !(restore_slot == KEY_W'(slot) && delta_used != 0);
        end

        mold_reference_state #(
            .SLOTS(SLOTS), .EPOCH_W(EPOCH_W), .ENTRIES(REFERENCE_ENTRIES),
            .FILTER_SLOTS(REFERENCE_FILTER_SLOTS), .SUBSCRIPTION_LOCATES(REFERENCE_LOCATES)
        )
            reference_state (
                .seed_valid(restore_valid && restore_ready && restore_kind == 2'd2),
                .seed_slot(restore_slot), .seed_epoch(restore_epoch), .seed_sequence(restore_sequence),
                .observe(s_valid && s_ready), .book_available(reference_book_available), .*
            );
    end else begin : g_book_only
        assign {
            reference_faulted, ref_lookup_ready, ref_query_valid,
            ref_query_tag, ref_query_slot, ref_query_locate,
            ref_query_market, ref_query_status, ref_query_epoch,
            ref_query_next_sequence, ref_query_regular_eligible, ref_query_day_start,
            ref_query_symbol, ref_query_present, ref_query_directory,
            ref_query_action, ref_query_sho, ref_query_halt_known,
            ref_query_halt_observed, ref_query_halted, ref_query_system,
            ref_query_breach, ref_query_system_sequence, ref_query_breach_sequence,
            ref_query_directory_sequence, ref_query_action_sequence, ref_query_sho_sequence,
            ref_query_halt_sequences, ref_query_fault, ref_query_fault_sequence
        } = '0;
        wire unused_reference_inputs = &{
            ref_lookup_valid, ref_lookup_tag, ref_lookup_slot,
            ref_lookup_epoch, ref_lookup_locate, ref_lookup_market,
            ref_query_ready
        };
    end
endmodule

`default_nettype wire
