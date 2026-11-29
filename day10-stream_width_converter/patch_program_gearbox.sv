`timescale 1ns/1ps
`default_nettype none

// Compare and patch several sparse ranges as one native splice transaction.
module patch_program_gearbox #(
    parameter integer IN_BYTES=8, OUT_BYTES=5, MAX_FRAME=128, MAX_PREFIX=8, PATCH_OPS=3,
    parameter bit INPUT_FCS=0,
    localparam integer PREFIX_W=$clog2(MAX_PREFIX+1)
) (
    input wire clk,rst,
    input wire edit_valid,
    output wire edit_ready,
    input wire [15:0] edit_tag,edit_length,edit_trim_head,edit_trim_tail,
    input wire [PREFIX_W-1:0] edit_prefix_length,
    input wire [8*MAX_PREFIX-1:0] edit_prefix,
    input wire [PATCH_OPS*16-1:0] edit_patch_offsets,
    input wire [PATCH_OPS*4-1:0] edit_write_mask,edit_expect_mask,
    input wire [PATCH_OPS*32-1:0] edit_replacements,edit_expect_bytes,
    input wire edit_crc,edit_crc32c,

    input wire s_valid,
    output wire s_ready,
    input wire [8*IN_BYTES-1:0] s_data,
    input wire [IN_BYTES-1:0] s_keep,
    input wire s_first,s_last,

    output wire m_valid,
    input wire m_ready,
    output wire [8*OUT_BYTES-1:0] m_data,
    output wire [OUT_BYTES-1:0] m_keep,
    output wire m_first,m_last,
    output wire [15:0] m_tag,

    output wire report_valid,
    input wire report_ready,
    output wire [15:0] report_tag,report_input_bytes,report_output_bytes,
    output wire [2:0] report_status
);
    spliced_packet_gearbox #(
        .IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME),.MAX_PREFIX(MAX_PREFIX),
        .CHECK_FCS(INPUT_FCS),.PATCH_OPS(PATCH_OPS),.CHECK_PROGRAM(1)
    ) core (
        .edit_patch_offset(edit_patch_offsets),.edit_patch_keep({edit_expect_mask,edit_write_mask}),
        .edit_patch_bytes({edit_expect_bytes,edit_replacements}),.edit_crc({edit_crc32c,edit_crc}),.*
    );
endmodule

`default_nettype wire
