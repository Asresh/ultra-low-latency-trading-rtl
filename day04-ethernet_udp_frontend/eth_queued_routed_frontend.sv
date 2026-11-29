`timescale 1ns/1ps
`default_nettype none

module eth_queued_routed_frontend #(
    parameter logic [47:0] LOCAL_MAC = 48'h0200_0000_000a,
    parameter logic [31:0] LOCAL_IP = 32'hc000_020a,
    parameter integer MAX_FRAME = 1536,
    parameter integer MAX_PAYLOAD = 1472,
    parameter integer ROUTE_ROWS = 8,
    parameter integer ROUTE_EPOCH_W = 16,
    parameter integer RETRY_CYCLES = 32,
    parameter integer MAX_ATTEMPTS = 3,
    parameter integer ARP_BURST = 2,
    parameter integer HIGH_BURST = 3,
    parameter bit ALLOW_ZERO_UDP = 1'b1,
    parameter integer CLASSES = 8,
    parameter integer CLASS_DEPTH = 2,
    parameter integer TOKEN_W = 16,
    parameter integer COUNTER_W = 32,
    localparam integer CLASS_W = CLASSES > 1 ? $clog2(CLASSES) : 1,
    localparam integer ROW_W = $clog2(ROUTE_ROWS+1)
) (
    input wire clk,
    input wire rst,
    input wire mac_rx_valid,
    output wire mac_rx_ready,
    input wire [74:0] mac_rx_beat,
    output wire mac_tx_valid,
    input wire mac_tx_ready,
    output wire [73:0] mac_tx_beat,
    output wire [1:0] mac_tx_source,

    input wire rule_write_valid,
    output wire rule_write_ready,
    input wire [2:0] rule_write_index,
    input wire [255:0] rule_write_data,
    input wire rule_commit_valid,
    output wire rule_commit_ready,
    output wire [7:0] rule_epoch,
    output wire [CLASSES-1:0] rx_info_valid,
    input wire [CLASSES-1:0] rx_info_ready,
    output wire [CLASSES-1:0][383:0] rx_info_data,
    output wire [CLASSES-1:0] rx_payload_valid,
    input wire [CLASSES-1:0] rx_payload_ready,
    output wire [CLASSES-1:0][63:0] rx_payload_data,
    output wire [CLASSES-1:0][7:0] rx_payload_keep,
    output wire [CLASSES-1:0] rx_payload_first,
    output wire [CLASSES-1:0] rx_payload_last,

    input wire meter_tick,
    input wire admission_cfg_valid,
    output wire admission_cfg_ready,
    input wire [CLASS_W-1:0] admission_cfg_class,
    input wire [1:0] admission_cfg_mode,
    input wire [TOKEN_W-1:0] admission_cfg_packet_cap,
    input wire [TOKEN_W-1:0] admission_cfg_byte_cap,
    input wire [TOKEN_W-1:0] admission_cfg_packet_refill,
    input wire [TOKEN_W-1:0] admission_cfg_byte_refill,
    output wire admission_cfg_error,
    output wire admission_event,
    output wire [2:0] admission_result,
    output wire [15:0] admission_generation,
    output wire [383:0] admission_info,
    input wire class_snapshot,
    input wire [CLASS_W-1:0] class_index,
    input wire [3:0] class_stat_index,
    output wire [63:0] class_stat_data,
    output wire [31:0] class_snapshot_id,

    input wire [1:0] tx_desc_valid,
    output wire [1:0] tx_desc_ready,
    input wire [639:0] tx_desc_data,
    input wire [1:0] tx_allow_multicast,
    input wire [1:0] tx_require_current_epoch,
    input wire [1:0] tx_payload_valid,
    output wire [1:0] tx_payload_ready,
    input wire [127:0] tx_payload_data,
    input wire [15:0] tx_payload_keep,
    input wire [1:0] tx_payload_first,
    input wire [1:0] tx_payload_last,
    output wire tx_status_valid,
    input wire tx_status_ready,
    output wire [127:0] tx_status_data,
    output wire [31:0] tx_status_next_hop,
    output wire [ROW_W-1:0] tx_status_route_row,
    output wire [ROUTE_EPOCH_W-1:0] tx_status_epoch,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [ROW_W-1:0] cfg_row,
    input wire cfg_enabled,
    input wire cfg_tagged,
    input wire [11:0] cfg_vid,
    input wire [31:0] cfg_network,
    input wire [5:0] cfg_prefix,
    input wire cfg_reject,
    input wire [31:0] cfg_gateway,
    output wire cfg_error,
    input wire commit_valid,
    output wire commit_ready,
    output wire [ROUTE_EPOCH_W-1:0] active_epoch,

    input wire status_snapshot,
    input wire [4:0] status_index,
    output wire [31:0] status_read_data,
    output wire [31:0] status_snapshot_id
);
    wire native_info_valid, native_info_ready, native_payload_valid, native_payload_ready;
    wire [383:0] native_info;
    wire [63:0] native_payload_data;
    wire [7:0] native_payload_keep;
    wire native_payload_first, native_payload_last;

    eth_routed_udp_frontend #(
        .LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.MAX_FRAME(MAX_FRAME),.MAX_PAYLOAD(MAX_PAYLOAD),
        .ROUTE_ROWS(ROUTE_ROWS),.ROUTE_EPOCH_W(ROUTE_EPOCH_W),.RETRY_CYCLES(RETRY_CYCLES),
        .MAX_ATTEMPTS(MAX_ATTEMPTS),.ARP_BURST(ARP_BURST),.HIGH_BURST(HIGH_BURST),
        .ALLOW_ZERO_UDP(ALLOW_ZERO_UDP)
    ) endpoint (
        .rx_info_valid(native_info_valid),.rx_info_ready(native_info_ready),.rx_info_data(native_info),
        .rx_payload_valid(native_payload_valid),.rx_payload_ready(native_payload_ready),
        .rx_payload_data(native_payload_data),.rx_payload_keep(native_payload_keep),
        .rx_payload_first(native_payload_first),.rx_payload_last(native_payload_last),.*
    );

    eth_ingress_queues #(
        .CLASSES(CLASSES),.DEPTH(CLASS_DEPTH),.MAX_PAYLOAD(MAX_PAYLOAD),
        .TOKEN_W(TOKEN_W),.COUNTER_W(COUNTER_W)
    ) ingress (
        .s_info_valid(native_info_valid),.s_info_ready(native_info_ready),.s_info(native_info),
        .s_payload_valid(native_payload_valid),.s_payload_ready(native_payload_ready),
        .s_payload_data(native_payload_data),.s_payload_keep(native_payload_keep),
        .s_payload_first(native_payload_first),.s_payload_last(native_payload_last),
        .m_info_valid(rx_info_valid),.m_info_ready(rx_info_ready),.m_info(rx_info_data),
        .m_payload_valid(rx_payload_valid),.m_payload_ready(rx_payload_ready),
        .m_payload_data(rx_payload_data),.m_payload_keep(rx_payload_keep),
        .m_payload_first(rx_payload_first),.m_payload_last(rx_payload_last),.*
    );
endmodule

`default_nettype wire
