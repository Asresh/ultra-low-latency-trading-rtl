`timescale 1ns/1ps
`default_nettype none

// Share a physical receiver lane between live traffic and admitted replay.
// Selection is retained from the first offered beat through the final transfer.
module mold_repair_lane_mux #(
    parameter integer KEY_W = 2
) (
    input wire clk, rst,
    input wire [1:0] s_valid,
    output wire [1:0] s_ready,
    input wire [127:0] s_data,
    input wire [15:0] s_keep,
    input wire [1:0] s_first, s_last,
    input wire [2*KEY_W-1:0] s_slot,
    output wire m_valid,
    input wire m_ready,
    output wire [63:0] m_data,
    output wire [7:0] m_keep,
    output wire m_first, m_last,
    output wire [KEY_W-1:0] m_slot
);
    wire unused_repair;
    mold_repair_lane_mux_with_source #(.KEY_W(KEY_W)) route (.m_repair(unused_repair), .*);
endmodule

`default_nettype wire
