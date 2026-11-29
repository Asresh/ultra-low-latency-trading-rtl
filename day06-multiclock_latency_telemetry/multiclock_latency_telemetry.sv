`timescale 1ns/1ps
`default_nettype none

module multiclock_latency_telemetry #(
    parameter integer PROBES = 3,
    parameter integer TAG_W = 16,
    parameter integer CLASS_W = 2,
    parameter integer FIFO_ADDRESS_W = 3,
    parameter integer TABLE_INDEX_W = 4,
    parameter integer SCAN_LOG = 3,
    parameter integer HIST_BINS = 24,
    parameter integer HIST_COUNTER_W = 32,
    parameter integer TRACE_ADDRESS_W = 4,
    parameter integer ADDRESS_W = 12
) (
    input  wire                            ref_clk,
    input  wire                            power_reset,
    input  wire                            pps_async,
    input  wire [PROBES-1:0]              probe_clk,
    input  wire [PROBES-1:0]              probe_valid,
    output wire [PROBES-1:0]              probe_ready,
    input  wire [PROBES*TAG_W-1:0]        probe_tags,
    input  wire [PROBES*CLASS_W-1:0]      probe_classes,
    input  wire [PROBES-1:0]              probe_end,

    input  wire [ADDRESS_W-1:0]           s_awaddr,
    input  wire                           s_awvalid,
    output wire                           s_awready,
    input  wire [31:0]                    s_wdata,
    input  wire [3:0]                     s_wstrb,
    input  wire                           s_wvalid,
    output wire                           s_wready,
    output wire [1:0]                     s_bresp,
    output wire                           s_bvalid,
    input  wire                           s_bready,
    input  wire [ADDRESS_W-1:0]           s_araddr,
    input  wire                           s_arvalid,
    output wire                           s_arready,
    output wire [31:0]                    s_rdata,
    output wire [1:0]                     s_rresp,
    output wire                           s_rvalid,
    input  wire                           s_rready,

    output wire                           event_valid,
    input  wire                           event_ready,
    output wire [319:0]                   event_data,
    output wire                           hist_valid,
    input  wire                           hist_ready,
    output wire [127:0]                   hist_word,
    output wire                           hist_first,
    output wire                           hist_last,
    output wire                           trace_valid,
    input  wire                           trace_ready,
    output wire [319:0]                   trace_word,
    output wire                           trace_first,
    output wire                           trace_last,

    output wire                           pps_valid,
    input  wire                           pps_ready,
    output wire [63:0]                    pps_ticks,
    output wire [63:0]                    pps_nanoseconds,
    output wire [63:0]                    now_tick,
    output wire [63:0]                    now_ns,
    output wire                           epoch_exhausted,
    output wire [7:0]                     event_epoch
);
    wire unused_observation_reset, unused_observation_valid;
    wire [127:0] unused_observation_data;

    // Keep the original public pinout for users that do not attach a recorder.
    multiclock_latency_telemetry_observed #(
        .PROBES(PROBES), .TAG_W(TAG_W), .CLASS_W(CLASS_W),
        .FIFO_ADDRESS_W(FIFO_ADDRESS_W), .TABLE_INDEX_W(TABLE_INDEX_W), .SCAN_LOG(SCAN_LOG),
        .HIST_BINS(HIST_BINS), .HIST_COUNTER_W(HIST_COUNTER_W), .TRACE_ADDRESS_W(TRACE_ADDRESS_W),
        .ADDRESS_W(ADDRESS_W)
    ) core (
        .observation_reset(unused_observation_reset),
        .observation_valid(unused_observation_valid),
        .observation_data(unused_observation_data),
        .*
    );
endmodule

`default_nettype wire
