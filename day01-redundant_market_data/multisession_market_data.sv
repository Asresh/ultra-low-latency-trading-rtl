`timescale 1ns/1ps
`default_nettype none

module multisession_market_data #(
    parameter integer SLOTS = 3,
    parameter integer PACKET_BYTES = 256,
    parameter integer MESSAGE_BYTES = 64,
    parameter integer BLOCKS = 16,
    parameter integer WINDOW = 8,
    parameter integer GAP_TICKS = 32,
    parameter integer REQUEST_MAX = 8,
    parameter integer EPOCH_W = 16,
    parameter integer WAIT_W = 16,
    parameter logic [16*SLOTS-1:0] MAX_REQUESTS_PER_HEAD = '0,
    parameter logic [4*SLOTS-1:0] RETRY_BACKOFF_SHIFT = '0,
    parameter bit ENABLE_REFERENCE_DATA = 0,
    localparam integer SLOT_W = SLOTS > 1 ? $clog2(SLOTS) : 1,
    localparam integer KEY_W = $clog2(SLOTS + 1)
) (
    input  wire                     clk,
    input  wire                     rst,

    input  wire                     cfg_valid,
    output wire                     cfg_ready,
    input  wire [KEY_W-1:0]         cfg_slot,
    input  wire [EPOCH_W-1:0]        cfg_expected_epoch,
    input  wire                     cfg_enable,
    input  wire                     cfg_force,
    input  wire [79:0]              cfg_session,
    input  wire [63:0]              cfg_sequence,
    input  wire [WAIT_W-1:0]        cfg_request_spacing,

    output wire                     ack_valid,
    input  wire                     ack_ready,
    output wire [1:0]              ack_status,
    output wire [KEY_W-1:0]         ack_slot,
    output wire [EPOCH_W-1:0]        ack_epoch,
    output wire                     ack_active,
    output wire [1:0]              ack_cut_lanes,

    input  wire [1:0]              feed_valid,
    output wire [1:0]              feed_ready,
    input  wire [127:0]            feed_data,
    input  wire [15:0]             feed_keep,
    input  wire [1:0]              feed_first,
    input  wire [1:0]              feed_last,
    input  wire [2*KEY_W-1:0]       feed_slots,

    output wire                     event_valid,
    input  wire                     event_ready,
    output wire [SLOT_W-1:0]        event_slot,
    output wire [EPOCH_W-1:0]        event_epoch,
    output wire [587:0]            event_data,
    output wire                     request_valid,
    input  wire                     request_ready,
    output wire [SLOT_W-1:0]        request_slot,
    output wire [EPOCH_W-1:0]        request_epoch,
    output wire [159:0]            request_data,

    input  wire [KEY_W-1:0]         monitor_slot,
    input  wire                     monitor_snapshot,
    input  wire [3:0]              monitor_index,
    output wire                     monitor_valid,
    output wire                     monitor_active,
    output wire                     monitor_fenced,
    output wire [EPOCH_W-1:0]        monitor_epoch,
    output wire [79:0]              monitor_session,
    output wire [63:0]              monitor_expected,
    output wire [63:0]              monitor_high_water,
    output wire                     monitor_gap,
    output wire                     monitor_end,
    output wire [5:0]              monitor_occupancy,
    output wire [31:0]             monitor_statistic,
    output wire [5:0]              monitor_peak,
    output wire [WAIT_W-1:0]        monitor_cooldown,
    output wire [63:0]             monitor_packets,
    output wire [31:0]             monitor_events,
    output wire [31:0]             monitor_requests,
    output logic [63:0]            discarded_packets
);
    wire unused_integrity_valid, unused_integrity_suspect;
    wire [SLOT_W-1:0] unused_integrity_slot;
    wire [EPOCH_W+156+96+2*$clog2(MESSAGE_BYTES+1)-1:0] unused_integrity_data;
    wire [31:0] unused_integrity_stats;

    integrity_market_data #(
        .SLOTS(SLOTS), .PACKET_BYTES(PACKET_BYTES), .MESSAGE_BYTES(MESSAGE_BYTES),
        .BLOCKS(BLOCKS), .WINDOW(WINDOW), .GAP_TICKS(GAP_TICKS), .REQUEST_MAX(REQUEST_MAX),
        .EPOCH_W(EPOCH_W), .WAIT_W(WAIT_W), .MAX_REQUESTS_PER_HEAD(MAX_REQUESTS_PER_HEAD),
        .RETRY_BACKOFF_SHIFT(RETRY_BACKOFF_SHIFT), .RETIRED_HISTORY(0),
        .ENABLE_REFERENCE_DATA(ENABLE_REFERENCE_DATA)
    ) receiver (
        .feed_repair(2'b0), .integrity_valid(unused_integrity_valid), .integrity_ready(1'b1),
        .integrity_slot(unused_integrity_slot), .integrity_data(unused_integrity_data),
        .integrity_stats_index(4'b0), .integrity_stats_data(unused_integrity_stats),
        .integrity_suspect(unused_integrity_suspect), .*
    );
endmodule

`default_nettype wire
