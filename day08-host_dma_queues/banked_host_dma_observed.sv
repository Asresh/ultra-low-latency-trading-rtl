`timescale 1ns/1ps
`default_nettype none

// Native banked DMA with passive, host-readable AXI fault evidence.
module banked_host_dma_observed #(
    parameter integer JOURNAL_DEPTH=4,SEQ_W=24,DROP_W=16,
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer MAX_PACKET_BYTES = 512,
    parameter integer MAX_BURST = 16,
    parameter integer CAPTURE_TIMEOUT = 128,
    parameter integer MAX_SEGMENTS = 8,
    parameter bit ENABLE_LINKED_SEGMENTS = 1'b0,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1,
    localparam integer EVENT_W=282+BANK_W,DOMAINS=2*(BANKS+1),
    localparam integer COUNT_W=$clog2(JOURNAL_DEPTH+1)
) (
    input wire clk,
    input wire reset,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire [BANK_W-1:0] cfg_bank,
    input wire cfg_enable,
    input wire [63:0] cfg_submission_base,
    input wire [63:0] cfg_completion_base,
    input wire [63:0] cfg_payload_low,
    input wire [63:0] cfg_payload_high,
    input wire [31:0] cfg_seed,
    input wire [7:0] cfg_irq_batch,
    input wire [31:0] cfg_irq_delay,
    output wire cfg_ack,
    output wire cfg_ok,

    input wire host_valid,
    output wire host_ready,
    input wire [BANK_W-1:0] host_bank,
    input wire [31:0] host_submit_tail,
    input wire [31:0] host_complete_head,
    output wire host_ack,
    output wire host_ok,

    output wire [BANKS-1:0] inspect_enabled,
    output wire [BANKS-1:0][31:0] inspect_sq_head,
    output wire [BANKS-1:0][31:0] inspect_sq_tail,
    output wire [BANKS-1:0][31:0] inspect_cq_head,
    output wire [BANKS-1:0][31:0] inspect_cq_tail,
    output wire [BANKS-1:0][7:0] inspect_irq_backlog,
    input wire [BANKS-1:0] irq_ack,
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
    output wire [BANKS-1:0][63:0] cycles,
    output wire [BANKS-1:0][31:0] completed,
    output wire [BANKS-1:0][31:0] rejected,
    output wire [BANKS-1:0][63:0] pull_bytes,
    output wire [BANKS-1:0][63:0] push_bytes,

    input wire [31:0] run_identity,
    input wire ctl_valid,
    output wire ctl_ready,
    input wire [1:0] ctl_op,
    input wire ctl_fabric,ctl_write,
    input wire [BANK_W-1:0] ctl_bank,
    input wire [31:0] ctl_run,
    input wire [SEQ_W-1:0] ctl_sequence,
    output wire report_valid,
    input wire report_ready,
    output wire [2:0] report_status,
    output wire [1:0] report_op,
    output wire report_fabric,report_write,
    output wire [BANK_W-1:0] report_bank,
    output wire [31:0] report_run,
    output wire [SEQ_W-1:0] report_sequence,
    output wire [COUNT_W-1:0] report_count,
    output wire [DROP_W-1:0] report_drops,
    output wire report_exhausted,
    output wire [EVENT_W-1:0] report_payload,
    output wire [31:0] active_run,
    output wire [DOMAINS-1:0] pending_domains,overflow_domains,exhausted_domains
);

    wire [BANKS-1:0] read_issue,write_issue;
    wire [1:0] event_valid,event_fabric;
    wire [1:0][BANK_W-1:0] event_bank;
    wire [1:0][EVENT_W-1:0] event_payload;

    banked_host_dma_core #(.BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .MAX_BURST(MAX_BURST),.CAPTURE_TIMEOUT(CAPTURE_TIMEOUT),.MAX_SEGMENTS(MAX_SEGMENTS),
        .ENABLE_LINKED_SEGMENTS(ENABLE_LINKED_SEGMENTS)) dma (.*);

    dma_axi_fault_events #(.BANKS(BANKS)) faults (.*);
    dma_fault_journal #(.BANKS(BANKS),.DEPTH(JOURNAL_DEPTH),.SEQ_W(SEQ_W),.DROP_W(DROP_W)) journal (.*);
endmodule

`default_nettype wire
