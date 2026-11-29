`timescale 1ns/1ps

module redundant_market_data #(
    parameter integer PACKET_BYTES = 1536,
    parameter integer MESSAGE_BYTES = 64,
    parameter integer BLOCKS = 64,
    parameter integer WINDOW = 16,
    parameter integer GAP_TICKS = 64,
    parameter integer REQUEST_MAX = 32,
    parameter integer MAX_REQUESTS_PER_HEAD = 0,
    parameter integer RETRY_BACKOFF_SHIFT = 0
) (
    input  logic         clk,
    input  logic         rst,

    input  logic         cfg_valid,
    output logic         cfg_ready,
    input  logic [79:0]  cfg_session,
    input  logic [63:0]  cfg_sequence,

    input  logic [1:0]   feed_valid,
    output logic [1:0]   feed_ready,
    input  logic [127:0] feed_data,
    input  logic [15:0]  feed_keep,
    input  logic [1:0]   feed_first,
    input  logic [1:0]   feed_last,

    output logic         event_valid,
    input  logic         event_ready,
    output logic [587:0] event_data,

    output logic         request_valid,
    input  logic         request_ready,
    output logic [159:0] request_data,

    output logic [63:0]  expected_sequence,
    output logic [63:0]  high_water,
    output logic         gap_pending,
    output logic         session_end_seen,
    output logic [5:0]   reorder_occupancy,

    input  logic         stats_snapshot,
    input  logic [3:0]   stats_index,
    output logic [31:0]  stats_data,
    output logic [5:0]   stats_peak
);
    wire unused_store, unused_duplicate, unused_stale;
    wire [1:0] unused_source;
    wire [63:0] unused_sequence;
    wire [15:0] unused_length;
    wire [8*MESSAGE_BYTES-1:0] unused_body;

    mold_receiver_pipeline #(
        .PACKET_BYTES(PACKET_BYTES), .MESSAGE_BYTES(MESSAGE_BYTES), .BLOCKS(BLOCKS),
        .WINDOW(WINDOW), .GAP_TICKS(GAP_TICKS), .REQUEST_MAX(REQUEST_MAX),
        .MAX_REQUESTS_PER_HEAD(MAX_REQUESTS_PER_HEAD), .RETRY_BACKOFF_SHIFT(RETRY_BACKOFF_SHIFT)
    ) receiver (
        .feed_repair(2'b00), .observe_store(unused_store), .observe_duplicate(unused_duplicate),
        .observe_stale(unused_stale), .observe_source(unused_source), .observe_sequence(unused_sequence),
        .observe_length(unused_length), .observe_body(unused_body), .*
    );
endmodule
