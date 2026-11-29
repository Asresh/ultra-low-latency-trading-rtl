`timescale 1ns/1ps
`default_nettype none

// Control-plane-enabled top; AXI-Lite and all DMA/stream signals share clk.
module banked_host_dma_axil #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer MAX_PACKET_BYTES = 512,
    parameter integer MAX_BURST = 16,
    parameter integer CAPTURE_TIMEOUT = 128,
    parameter integer MAX_SEGMENTS = 8,
    parameter bit ENABLE_LINKED_SEGMENTS = 1'b0,
    parameter integer AGE_W = 16,
    parameter integer EPOCH_W = 16,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1,
    localparam integer COUNT_W = RING_LOG+1
) (
    input wire clk,
    input wire reset,
    input wire axil_awvalid,
    output wire axil_awready,
    input wire [16:0] axil_awaddr,
    input wire [2:0] axil_awprot,
    input wire axil_wvalid,
    output wire axil_wready,
    input wire [31:0] axil_wdata,
    input wire [3:0] axil_wstrb,
    output wire axil_bvalid,
    input wire axil_bready,
    output wire [1:0] axil_bresp,
    input wire axil_arvalid,
    output wire axil_arready,
    input wire [16:0] axil_araddr,
    input wire [2:0] axil_arprot,
    output wire axil_rvalid,
    input wire axil_rready,
    output wire [31:0] axil_rdata,
    output wire [1:0] axil_rresp,

    output wire [BANKS-1:0] irq,

    output wire packet_valid,
    input wire packet_ready,
    output wire [63:0] packet_data,
    output wire [7:0] packet_keep,
    output wire packet_first,
    output wire packet_last,
    output wire [15:0] packet_tag,
    output wire [BANK_W-1:0] packet_bank,
    output wire [63:0] packet_cookie,

    output wire [BANKS-1:0] capture_valid,
    input wire [BANKS-1:0] capture_ready,
    output wire [BANKS-1:0][15:0] capture_tag,
    output wire [BANKS-1:0][31:0] capture_length,
    output wire [BANKS-1:0] capture_abort,
    input wire [BANKS-1:0] s_packet_valid,
    output wire [BANKS-1:0] s_packet_ready,
    input wire [BANKS-1:0][63:0] s_packet_data,
    input wire [BANKS-1:0][7:0] s_packet_keep,
    input wire [BANKS-1:0] s_packet_first,
    input wire [BANKS-1:0] s_packet_last,

    output wire arvalid,
    input wire arready,
    output wire [63:0] araddr,
    output wire [7:0] arlen,
    output wire [2:0] arsize,
    output wire [1:0] arburst,
    input wire rvalid,
    output wire rready,
    input wire [63:0] rdata,
    input wire [1:0] rresp,
    input wire rlast,
    output wire awvalid,
    input wire awready,
    output wire [63:0] awaddr,
    output wire [7:0] awlen,
    output wire [2:0] awsize,
    output wire [1:0] awburst,
    output wire wvalid,
    input wire wready,
    output wire [63:0] wdata,
    output wire [7:0] wstrb,
    output wire wlast,
    input wire bvalid,
    output wire bready,
    input wire [1:0] bresp,

    output wire [BANKS-1:0] busy,
    output wire [BANKS-1:0][1:0] fatal_code,
    output wire axi_read_quarantined,
    output wire axi_write_quarantined,

    output wire note_valid,
    input wire note_ready,
    output wire [BANK_W-1:0] note_bank,
    output wire [EPOCH_W-1:0] note_epoch,
    output wire [15:0] note_vector,
    output wire [2:0] note_reason,
    output wire [31:0] note_head,
    output wire [31:0] note_first,
    output wire [31:0] note_tail,
    output wire [COUNT_W-1:0] note_count,
    output wire [COUNT_W-1:0] note_unreturned,
    output wire [AGE_W-1:0] note_age,
    output wire [COUNT_W-1:0] note_threshold,
    output wire [BANKS-1:0][EPOCH_W-1:0] current_epoch,
    output wire [BANKS-1:0] epoch_exhausted,
    output wire [BANKS-1:0] cursor_fault
);
    wire cfg_valid, cfg_ready, cfg_enable, cfg_ack, cfg_ok;
    wire [BANK_W-1:0] cfg_bank;
    wire [63:0] cfg_submission_base, cfg_completion_base, cfg_payload_low, cfg_payload_high;
    wire [31:0] cfg_seed, cfg_irq_delay;
    wire [7:0] cfg_irq_batch;
    wire host_valid, host_ready, host_ack, host_ok;
    wire [BANK_W-1:0] host_bank;
    wire [31:0] host_submit_tail, host_complete_head;
    wire note_cfg_valid, note_cfg_ready, note_cfg_error;
    wire [BANK_W-1:0] note_cfg_bank;
    wire [1:0] note_cfg_mode;
    wire [COUNT_W-1:0] note_cfg_min, note_cfg_max;
    wire [AGE_W-1:0] note_cfg_delay;
    wire [15:0] note_cfg_vector;
    wire [BANKS-1:0] inspect_enabled, irq_ack;
    wire [BANKS-1:0][31:0] inspect_sq_head, inspect_sq_tail, inspect_cq_head, inspect_cq_tail;
    wire [BANKS-1:0][7:0] inspect_irq_backlog;
    wire [BANKS-1:0][63:0] cycles, pull_bytes, push_bytes;
    wire [BANKS-1:0][31:0] completed, rejected;

    banked_host_dma #(
        .BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_PACKET_BYTES(MAX_PACKET_BYTES),.MAX_BURST(MAX_BURST),
        .CAPTURE_TIMEOUT(CAPTURE_TIMEOUT),.MAX_SEGMENTS(MAX_SEGMENTS),
        .ENABLE_LINKED_SEGMENTS(ENABLE_LINKED_SEGMENTS)
    ) dma (.*);
    dma_banked_cq_notify #(.BANKS(BANKS),.RING_LOG(RING_LOG),.AGE_W(AGE_W),.EPOCH_W(EPOCH_W)) broker (
        .native_enabled(inspect_enabled),.native_head(inspect_cq_head),.native_tail(inspect_cq_tail),
        .native_cfg_valid(cfg_valid),.native_cfg_ready(cfg_ready),.native_cfg_bank(cfg_bank),
        .native_cfg_ack(cfg_ack),.native_cfg_ok(cfg_ok),.configuring(),
        .*
    );
    dma_axil_control #(.BANKS(BANKS),.RING_LOG(RING_LOG),.AGE_W(AGE_W),.EPOCH_W(EPOCH_W)) control (.*);
endmodule

`default_nettype wire
