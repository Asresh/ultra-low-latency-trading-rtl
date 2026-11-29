`timescale 1ns/1ps
`default_nettype none
`include "frontend_codes.svh"

module eth_dual_udp_ingress #(
    parameter integer MAX_FRAME=1536,
    parameter integer MAX_EXT_BYTES=128,
    parameter bit ALLOW_IPV4_ZERO_UDP=1'b0,
    parameter integer ROWS=8,
    parameter integer QUEUES=8,
    parameter integer EPOCH_W=16,
    localparam integer ROW_W=ROWS > 1 ? $clog2(ROWS) : 1
) (
    input wire clk,
    input wire rst,
    input wire [63:0] timestamp,
    input wire mac_valid,
    output wire mac_ready,
    input wire [74:0] mac_beat,
    output wire [31:0] ipv4_frames, ipv6_frames, other_frames, malformed_prefixes,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [ROW_W-1:0] cfg_row,
    input wire [383:0] cfg_rule,
    input wire commit_valid,
    output wire commit_ready,
    output wire cfg_error,
    output wire [EPOCH_W-1:0] active_epoch,

    output wire info_valid,
    input wire info_ready,
    output logic info_ipv6,
    output logic [7:0] info_reason,
    output logic info_rule_hit,
    output logic [ROW_W-1:0] info_rule,
    output logic [3:0] info_queue,
    output logic [31:0] info_hash,
    output logic [EPOCH_W-1:0] info_epoch,
    output logic [63:0] info_tick,
    output logic [15:0] info_length,
    output logic [639:0] info_native,

    output wire payload_valid,
    input wire payload_ready,
    output wire [63:0] payload_data,
    output wire [7:0] payload_keep,
    output wire payload_first,
    output wire payload_last
);
    typedef enum logic [1:0] {IDLE, REPORT, PAYLOAD} state_t;
    state_t state;
    logic prefer_ipv6, drain_needed;
    wire [1:0] mac_lane_valid, mac_lane_ready, report_valid, report_ready;
    wire [1:0] data_valid, data_ready, data_first, data_last;
    wire [1:0][63:0] data_words;
    wire [1:0][7:0] data_keeps;
    wire [74:0] lane_beat;
    wire [63:0] lane_tick;
    wire [383:0] info4;
    wire [639:0] info6;
    wire selected = report_valid[1] && (!report_valid[0] || prefer_ipv6);
    wire choose = !rst && state == IDLE && (|report_valid);
    wire [7:0] validated = selected ? info6[639:632] : info4[383:376];
    wire [15:0] length = selected ? info6[127:112] : info4[95:80];
    wire [63:0] arrival_tick = selected ? info6[575:512] : info4[351:288];
    wire matched, reject_rule;
    wire [ROW_W-1:0] rule_index;
    wire [3:0] classified_queue;
    wire [31:0] flow_hash;
    wire successful = validated == `FE_OK;
    wire emit = !rst && state == PAYLOAD && info_reason == `FE_OK;

    assign report_ready = choose ? (selected ? 2'b10 : 2'b01) : 2'b0;
    assign info_valid = !rst && state == REPORT;
    assign payload_valid = emit && data_valid[info_ipv6];
    assign payload_data = payload_valid ? data_words[info_ipv6] : 64'b0;
    assign payload_keep = payload_valid ? data_keeps[info_ipv6] : 8'b0;
    assign payload_first = payload_valid && data_first[info_ipv6];
    assign payload_last = payload_valid && data_last[info_ipv6];
    assign data_ready = !rst && state == PAYLOAD && (!emit || payload_ready) ?
                         (info_ipv6 ? 2'b10 : 2'b01) : 2'b0;
    wire drains = (|(data_ready & data_valid & data_last));
    wire unused_cfg_ready, unused_commit_ready;
    wire [7:0] unused_epoch;

    eth_mac_dispatch #(.SECOND_IPV6(1'b1)) ingress_split (
        .clk,.rst,.clock_tick(timestamp),.s_valid(mac_valid),.s_ready(mac_ready),.s_beat(mac_beat),
        .m_valid(mac_lane_valid),.m_ready(mac_lane_ready),.m_beat(lane_beat),.m_tick(lane_tick),
        .ipv4_frames,.arp_frames(ipv6_frames),.other_frames,.malformed_prefixes
    );

    eth_rx_path #(.MAX_FRAME(MAX_FRAME),.ALLOW_ZERO_UDP(ALLOW_IPV4_ZERO_UDP),
                  .BYPASS_RULE_TABLE(1'b1)) rx4 (
        .clk,.rst,.timestamp(lane_tick),.mac_valid(mac_lane_valid[0]),.mac_ready(mac_lane_ready[0]),
        .mac_data(lane_beat[63:0]),.mac_keep(lane_beat[71:64]),.mac_last(lane_beat[72]),
        .mac_first(lane_beat[73]),.mac_bad(lane_beat[74]),
        .rule_write_valid(1'b0),.rule_write_ready(unused_cfg_ready),.rule_write_index(3'b0),
        .rule_write_data(256'b0),.rule_commit_valid(1'b0),.rule_commit_ready(unused_commit_ready),
        .rule_epoch(unused_epoch),.info_valid(report_valid[0]),.info_ready(report_ready[0]),
        .info_data(info4),.payload_valid(data_valid[0]),.payload_ready(data_ready[0]),
        .payload_data(data_words[0]),.payload_keep(data_keeps[0]),
        .payload_first(data_first[0]),.payload_last(data_last[0])
    );

    eth_ipv6_udp_rx #(.MAX_FRAME(MAX_FRAME),.MAX_EXT_BYTES(MAX_EXT_BYTES)) rx6 (
        .clk,.rst,.timestamp(lane_tick),.mac_valid(mac_lane_valid[1]),.mac_ready(mac_lane_ready[1]),
        .mac_beat(lane_beat),.info_valid(report_valid[1]),.info_ready(report_ready[1]),
        .info_data(info6),.payload_valid(data_valid[1]),.payload_ready(data_ready[1]),
        .payload_data(data_words[1]),.payload_keep(data_keeps[1]),
        .payload_first(data_first[1]),.payload_last(data_last[1])
    );

    eth_ip_flow_rules #(.ROWS(ROWS),.QUEUES(QUEUES),.EPOCH_W(EPOCH_W)) policy (
        .clk,.rst,.cfg_valid,.cfg_ready,.cfg_row,.cfg_rule,.commit_valid,.commit_ready,.cfg_error,.active_epoch,
        .ipv6(selected),.source_address(selected ? info6[415:288] : {96'b0,info4[191:160]}),
        .destination_address(selected ? info6[287:160] : {96'b0,info4[159:128]}),
        .source_port(selected ? info6[159:144] : info4[127:112]),
        .destination_port(selected ? info6[143:128] : info4[111:96]),
        .vlan_depth(selected ? info6[1:0] : info4[7:6]),
        .outer_vid(selected ? info6[91:80] : info4[59:48]),
        .inner_vid(selected ? info6[75:64] : info4[43:32]),
        .match_valid(matched),.match_drop(reject_rule),.match_row(rule_index),
        .match_queue(classified_queue),.flow_hash
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            {prefer_ipv6,drain_needed,info_ipv6,info_reason,info_rule_hit,info_rule,
             info_queue,info_hash,info_epoch,info_tick,info_length,info_native} <= '0;
        end else begin
            case (state)
                IDLE: if (choose) begin
                    prefer_ipv6 <= !selected;
                    drain_needed <= successful && length != 0;
                    info_ipv6 <= selected;
                    info_reason <= !successful ? validated :
                                   !matched ? `FE_RULE_MISS : reject_rule ? `FE_RULE_DROP : `FE_OK;
                    info_rule_hit <= successful && matched;
                    info_rule <= successful && matched ? rule_index : '0;
                    info_queue <= successful && matched ? classified_queue : '0;
                    info_hash <= successful ? flow_hash : '0;
                    info_epoch <= active_epoch;
                    info_tick <= arrival_tick;
                    info_length <= length;
                    info_native <= selected ? info6 : 640'(info4);
                    state <= REPORT;
                end
                REPORT: if (info_ready) begin
                    if (drain_needed)
                        state <= PAYLOAD;
                    else
                        state <= IDLE;
                end
                PAYLOAD: if (drains)
                    state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule

`default_nettype wire
