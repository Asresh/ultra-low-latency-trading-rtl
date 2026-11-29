`timescale 1ns/1ps
`default_nettype none
`include "replay_codes.svh"

// Store a timestamped stream once, then replay it at one event per clock.
module timestamped_stream_replayer #(
    parameter integer DEPTH = 16,
    localparam integer COUNT_W = $clog2(DEPTH+1)
) (
    input  wire                  clk,
    input  wire                  rst,
    input  wire                  cfg_valid,
    output wire                  cfg_ready,
    input  wire [2:0]            cfg_op,
    input  wire [31:0]           cfg_tick,
    input  wire [63:0]           cfg_data,
    input  wire [7:0]            cfg_keep,
    input  wire                  cfg_last,
    input  wire [15:0]           cfg_tag,
    input  wire [15:0]           cfg_repeats,
    input  wire [31:0]           cfg_gap,
    output logic                 rsp_valid,
    input  wire                  rsp_ready,
    output logic [3:0]           rsp_status,
    output logic [COUNT_W-1:0]   rsp_length,
    output logic                 m_valid,
    input  wire                  m_ready,
    output logic [63:0]          m_data,
    output logic [7:0]           m_keep,
    output logic                 m_last,
    output logic [15:0]          m_tag,
    output logic [47:0]          m_due,
    output logic [47:0]          m_offered,
    output logic [15:0]          m_pass,
    output logic                 active,
    output logic                 paused,
    output logic                 done,
    output logic [47:0]          now_tick,
    output logic [31:0]          emitted_beats,
    output logic [31:0]          emitted_packets,
    output logic [31:0]          late_beats,
    output logic [31:0]          completed_passes
);
    wire [15:0] unused_phase;
    wire [63:0] unused_start_wall, unused_offered_wall, unused_expected, unused_observed;
    wire unused_fault;

    rational_stream_replayer #(.DEPTH(DEPTH),.RATE_CONTROL(1'b0)) core (
        .wall_tick(64'd0),.cfg_rate_integer(16'd1),.cfg_rate_fraction(16'd0),
        .cfg_rate_denominator(16'd1),.clock_phase(unused_phase),.run_start_wall(unused_start_wall),
        .m_offered_wall(unused_offered_wall),.clock_fault(unused_fault),.fault_expected(unused_expected),
        .fault_observed(unused_observed),.*
    );
endmodule

`default_nettype wire
