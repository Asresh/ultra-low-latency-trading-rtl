`timescale 1ns/1ps
`default_nettype none

module banked_host_dma #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer MAX_PACKET_BYTES = 512,
    parameter integer MAX_BURST = 16,
    parameter integer CAPTURE_TIMEOUT = 128,
    parameter integer MAX_SEGMENTS = 8,
    parameter bit ENABLE_LINKED_SEGMENTS = 1'b0,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1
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
    output wire [BANKS-1:0][63:0] push_bytes
);
    wire [BANKS-1:0] unused_read_issue,unused_write_issue;
    banked_host_dma_core #(.BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .MAX_BURST(MAX_BURST),.CAPTURE_TIMEOUT(CAPTURE_TIMEOUT),.MAX_SEGMENTS(MAX_SEGMENTS),
        .ENABLE_LINKED_SEGMENTS(ENABLE_LINKED_SEGMENTS)) core
        (.read_issue(unused_read_issue),.write_issue(unused_write_issue),.*);
endmodule

/* verilator lint_off DECLFILENAME */
module banked_host_dma_core #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer MAX_PACKET_BYTES = 512,
    parameter integer MAX_BURST = 16,
    parameter integer CAPTURE_TIMEOUT = 128,
    parameter integer MAX_SEGMENTS = 8,
    parameter bit ENABLE_LINKED_SEGMENTS = 1'b0,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1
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
    output wire [BANKS-1:0] read_issue,write_issue
);
    wire [BANKS-1:0] local_cfg_valid, local_cfg_ready, local_cfg_ack, local_cfg_ok;
    wire [BANKS-1:0] local_host_valid, local_host_ready, local_host_ok, stopped;
    wire [BANKS-1:0] bank_arvalid, bank_arready, bank_rvalid, bank_rready;
    wire [BANKS-1:0] bank_awvalid, bank_awready, bank_wvalid, bank_wready;
    wire [BANKS-1:0] bank_wlast, bank_bvalid, bank_bready;
    wire [BANKS-1:0][63:0] bank_araddr, bank_awaddr, bank_wdata;
    wire [BANKS-1:0][7:0] bank_arlen, bank_awlen, bank_wstrb;
    wire [BANKS-1:0] output_valid, output_ready, output_first, output_last;
    wire [BANKS-1:0][63:0] output_data, output_cookie;
    wire [BANKS-1:0][15:0] output_tag;
    wire [BANKS-1:0][7:0] output_keep;
    wire packet_owned;

    initial begin
        if (BANKS < 1 || BANKS > 256 || RING_LOG < 1 || RING_LOG > 30)
            $fatal(1,"unsupported number of DMA banks or ring depth");
    end

    assign read_issue=bank_arvalid & bank_arready;
    assign write_issue=bank_awvalid & bank_awready;

    assign arsize = 3'd3;
    assign arburst = 2'b01;
    assign awsize = 3'd3;
    assign awburst = 2'b01;

    dma_bank_control #(.BANKS(BANKS),.RING_LOG(RING_LOG)) controls (
        .clk,.reset,.cfg_valid,.cfg_ready,.cfg_bank,.cfg_enable,.cfg_submission_base,
        .cfg_completion_base,.cfg_payload_low,.cfg_payload_high,.cfg_ack,.cfg_ok,
        .host_valid,.host_ready,.host_bank,.host_ack,.host_ok,
        .local_cfg_valid,.local_cfg_ready,.local_cfg_ack,.local_cfg_ok,
        .local_host_valid,.local_host_ready,.local_host_ok,.stopped
    );
    dma_axi_bank_mux #(.BANKS(BANKS)) memory_fabric (
        .clk,.reset,
        .bank_arvalid,.bank_arready,.bank_araddr,.bank_arlen,.bank_rvalid,.bank_rready,
        .bank_awvalid,.bank_awready,.bank_awaddr,.bank_awlen,.bank_wvalid,.bank_wready,
        .bank_wdata,.bank_wstrb,.bank_wlast,.bank_bvalid,.bank_bready,
        .arvalid,.arready,.araddr,.arlen,.rvalid,.rready,.rlast,.awvalid,.awready,.awaddr,.awlen,
        .wvalid,.wready,.wdata,.wstrb,.wlast,.bvalid,.bready,
        .read_quarantined(axi_read_quarantined),.write_quarantined(axi_write_quarantined)
    );
    dma_fabric_arbiter #(.BANKS(BANKS)) packet_egress (
        .clk,.reset,.request(output_valid),.finish(packet_valid && packet_ready && packet_last),
        .valid(packet_owned),.bank(packet_bank)
    );
    assign packet_valid = packet_owned && output_valid[packet_bank];
    assign packet_data = output_data[packet_bank];
    assign packet_keep = output_keep[packet_bank];
    assign packet_first = packet_valid && output_first[packet_bank];
    assign packet_last = packet_valid && output_last[packet_bank];
    assign packet_tag = output_tag[packet_bank];
    assign packet_cookie = output_cookie[packet_bank];

    for (genvar i = 0; i < BANKS; i++) begin : bank
        assign stopped[i] = fatal_code[i] != 0;
        assign output_ready[i] = packet_valid && packet_ready && packet_bank == BANK_W'(i);

        host_dma_queues #(
            .QUEUES(1),.RING_LOG(RING_LOG),.MAX_PACKET_BYTES(MAX_PACKET_BYTES),.MAX_BURST(MAX_BURST),
            .CAPTURE_TIMEOUT(CAPTURE_TIMEOUT),.MAX_SEGMENTS(MAX_SEGMENTS),.QUEUE_ID_BASE(i),
            .ENABLE_LINKED_SEGMENTS(ENABLE_LINKED_SEGMENTS)
        ) engine (
            .clk,.reset,
            .cfg_valid(local_cfg_valid[i]),.cfg_ready(local_cfg_ready[i]),.cfg_queue(1'b0),.cfg_enable,
            .cfg_submission_base,.cfg_completion_base,.cfg_payload_low,.cfg_payload_high,
            .cfg_seed,.cfg_irq_batch,.cfg_irq_delay,.cfg_ack(local_cfg_ack[i]),.cfg_ok(local_cfg_ok[i]),
            .host_valid(local_host_valid[i]),.host_ready(local_host_ready[i]),.host_queue(1'b0),
            .host_submit_tail,.host_complete_head,.host_ack(),.host_ok(local_host_ok[i]),
            .inspect_queue(1'b0),.inspect_enabled(inspect_enabled[i]),.inspect_sq_head(inspect_sq_head[i]),
            .inspect_sq_tail(inspect_sq_tail[i]),.inspect_cq_head(inspect_cq_head[i]),
            .inspect_cq_tail(inspect_cq_tail[i]),.inspect_irq_backlog(inspect_irq_backlog[i]),
            .irq_ack(irq_ack[i]),.irq(irq[i]),
            .packet_valid(output_valid[i]),.packet_ready(output_ready[i]),.packet_data(output_data[i]),
            .packet_keep(output_keep[i]),.packet_first(output_first[i]),.packet_last(output_last[i]),
            .packet_tag(output_tag[i]),.packet_queue(),.packet_cookie(output_cookie[i]),
            .capture_valid(capture_valid[i]),.capture_ready(capture_ready[i]),.capture_tag(capture_tag[i]),
            .capture_queue(),.capture_length(capture_length[i]),.capture_abort(capture_abort[i]),
            .s_packet_valid(s_packet_valid[i]),.s_packet_ready(s_packet_ready[i]),
            .s_packet_data(s_packet_data[i]),.s_packet_keep(s_packet_keep[i]),
            .s_packet_first(s_packet_first[i]),.s_packet_last(s_packet_last[i]),
            .arvalid(bank_arvalid[i]),.arready(bank_arready[i]),.araddr(bank_araddr[i]),
            .arlen(bank_arlen[i]),.arsize(),.arburst(),.rvalid(bank_rvalid[i]),.rready(bank_rready[i]),
            .rdata,.rresp,.rlast,
            .awvalid(bank_awvalid[i]),.awready(bank_awready[i]),.awaddr(bank_awaddr[i]),
            .awlen(bank_awlen[i]),.awsize(),.awburst(),
            .wvalid(bank_wvalid[i]),.wready(bank_wready[i]),.wdata(bank_wdata[i]),
            .wstrb(bank_wstrb[i]),.wlast(bank_wlast[i]),
            .bvalid(bank_bvalid[i]),.bready(bank_bready[i]),.bresp,
            .busy(busy[i]),.fatal_code(fatal_code[i]),.cycles(cycles[i]),.completed(completed[i]),
            .rejected(rejected[i]),.pull_bytes(pull_bytes[i]),.push_bytes(push_bytes[i])
        );
    end
endmodule

/* verilator lint_on DECLFILENAME */

`default_nettype wire
