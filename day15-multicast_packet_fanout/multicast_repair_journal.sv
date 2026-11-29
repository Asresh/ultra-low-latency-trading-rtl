`timescale 1ns/1ps
`default_nettype none

// A native replay journal with normal live cursors and a private, one-shot
// repair cursor. Host configuration replies have a separate holding mailbox.
module multicast_repair_journal #(
    parameter integer LIVE_PORTS=2,
    parameter integer PEERS=3,
    parameter integer ENTRIES=4,
    parameter integer COALESCE_CYCLES=6,
    parameter integer RETAIN=6,
    parameter integer MAX_BEATS=8,
    parameter integer DATA_BYTES=4,
    parameter integer SEQUENCE_W=48,
    parameter integer EPOCH_W=16,
    parameter integer SESSION_W=32,
    parameter integer TAG_W=16,
    localparam integer DATA_W=8*DATA_BYTES,
    localparam integer LIVE_W=$clog2(LIVE_PORTS+1),
    localparam integer PEER_W=$clog2(PEERS+1),
    localparam integer COUNT_W=$clog2(MAX_BEATS+1),
    localparam integer NACK_W=3+PEER_W+SESSION_W+EPOCH_W+SEQUENCE_W+TAG_W,
    localparam integer REPAIR_W=2+SESSION_W+EPOCH_W+2*SEQUENCE_W+2*TAG_W+
                               COUNT_W+MAX_BEATS*(DATA_W+DATA_BYTES),
    localparam integer CONFIG_W=3+2+LIVE_W+TAG_W+1+SEQUENCE_W,
    localparam integer QUEUED_W=$clog2(ENTRIES+1)
) (
    input wire clk,rst,
    input wire [EPOCH_W-1:0] reset_epoch,
    input wire [SEQUENCE_W-1:0] reset_sequence,
    output wire [EPOCH_W-1:0] journal_epoch,
    output wire [SEQUENCE_W-1:0] journal_next,journal_earliest,

    input wire s_valid,
    output wire s_ready,
    input wire [DATA_W-1:0] s_data,
    input wire [DATA_BYTES-1:0] s_keep,
    input wire s_last,
    input wire [TAG_W-1:0] s_tag,
    output wire ingress_report_valid,
    input wire ingress_report_ready,
    output wire [2:0] ingress_status,
    output wire [TAG_W-1:0] ingress_tag,
    output wire [SEQUENCE_W-1:0] ingress_sequence,

    input wire live_cfg_valid,
    output wire live_cfg_ready,
    input wire [1:0] live_cfg_op,
    input wire [LIVE_W-1:0] live_cfg_port,
    input wire [EPOCH_W-1:0] live_cfg_epoch,
    input wire [SEQUENCE_W-1:0] live_cfg_sequence,
    input wire [TAG_W-1:0] live_cfg_tag,
    output wire live_report_valid,
    input wire live_report_ready,
    output logic [CONFIG_W-1:0] live_report,
    output wire [LIVE_PORTS-1:0] live_valid,
    input wire [LIVE_PORTS-1:0] live_ready,
    output wire [LIVE_PORTS-1:0] live_gap,live_first,live_last,
    output wire [LIVE_PORTS*SEQUENCE_W-1:0] live_sequence,live_resume,
    output wire [LIVE_PORTS*DATA_W-1:0] live_data,
    output wire [LIVE_PORTS*DATA_BYTES-1:0] live_keep,
    output wire [LIVE_PORTS*TAG_W-1:0] live_tag,

    input wire [PEERS-1:0] peer_enabled,
    input wire [PEERS*SESSION_W-1:0] peer_sessions,
    input wire n_valid,
    output wire n_ready,
    input wire [PEER_W-1:0] n_peer,
    input wire [SESSION_W-1:0] n_session,
    input wire [EPOCH_W-1:0] n_epoch,
    input wire [SEQUENCE_W-1:0] n_sequence,
    input wire [TAG_W-1:0] n_tag,
    output wire n_result_valid,
    input wire n_result_ready,
    output wire [NACK_W-1:0] n_result,
    output wire [PEERS-1:0] m_valid,m_applicable,
    input wire [PEERS-1:0] m_ready,
    output wire [PEERS*REPAIR_W-1:0] m_result,
    output wire [QUEUED_W-1:0] queued
);
    localparam integer ALL_PORTS=LIVE_PORTS+1;
    localparam integer ALL_W=$clog2(ALL_PORTS+1);
    wire seek_valid,seek_ready,seek_result_valid,seek_result_ready;
    wire [EPOCH_W-1:0] seek_epoch;
    wire [SEQUENCE_W-1:0] seek_sequence;
    wire cfg_ready,core_report_valid;
    wire [2:0] seek_status;
    wire [1:0] core_report_op;
    wire [TAG_W-1:0] core_report_tag;
    wire core_enabled;
    wire [SEQUENCE_W-1:0] core_cursor;
    wire j_valid,j_ready,j_gap,j_first,j_last;
    wire [SEQUENCE_W-1:0] j_sequence,j_resume;
    wire [DATA_W-1:0] j_data;
    wire [DATA_BYTES-1:0] j_keep;
    wire [TAG_W-1:0] j_tag;
    logic owner_repair,live_inflight,live_pending;
    logic [LIVE_W-1:0] original_port;

    wire host_space=!live_inflight && (!live_pending || live_report_ready);
    assign live_report_valid=!rst && live_pending;
    assign live_cfg_ready=!rst && !seek_valid && cfg_ready && host_space;
    assign seek_ready=cfg_ready;
    assign seek_result_valid=core_report_valid && owner_repair;
    wire route_host=live_cfg_valid && live_cfg_ready;
    wire accept_seek=seek_valid && seek_ready;
    wire take_host_reply=core_report_valid && !owner_repair;
    wire [ALL_W-1:0] host_port=int'(live_cfg_port)<LIVE_PORTS ? ALL_W'(live_cfg_port) : ALL_W'(ALL_PORTS);

    always_ff @(posedge clk) begin
        if(rst) begin
            {owner_repair,live_inflight,live_pending,original_port,live_report}<='0;
        end else begin
            if(route_host || accept_seek)
                owner_repair<=accept_seek;
            if(live_report_ready)
                live_pending<=0;
            if(route_host) begin
                live_inflight<=1;
                original_port<=live_cfg_port;
            end
            if(take_host_reply) begin
                live_inflight<=0;
                live_pending<=1;
                live_report<={seek_status,core_report_op,original_port,core_report_tag,core_enabled,core_cursor};
            end
        end
    end

    multicast_replay_buffer #(
        .PORTS(ALL_PORTS),.RETAIN(RETAIN),.MAX_BEATS(MAX_BEATS),.DATA_BYTES(DATA_BYTES),
        .SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),.TAG_W(TAG_W),.ONE_SHOT_PORT(LIVE_PORTS)
    ) journal (
        .clk,.rst,.reset_epoch,.reset_sequence,
        .cfg_valid(seek_valid || (live_cfg_valid && host_space)),.cfg_ready,
        .cfg_op(seek_valid ? 2'd1 : live_cfg_op),
        .cfg_port(seek_valid ? ALL_W'(LIVE_PORTS) : host_port),
        .cfg_epoch(seek_valid ? seek_epoch : live_cfg_epoch),
        .cfg_sequence(seek_valid ? seek_sequence : live_cfg_sequence),
        .cfg_tag(seek_valid ? TAG_W'(0) : live_cfg_tag),
        .cfg_report_valid(core_report_valid),.cfg_report_ready(!owner_repair || seek_result_ready),
        .cfg_report_status(seek_status),.cfg_report_op(core_report_op),.cfg_report_port(),
        .cfg_report_tag(core_report_tag),.cfg_report_enabled(core_enabled),.cfg_report_cursor(core_cursor),
        .s_valid,.s_ready,.s_data,.s_keep,.s_last,.s_tag,
        .m_valid({j_valid,live_valid}),.m_ready({j_ready,live_ready}),
        .m_gap({j_gap,live_gap}),.m_first({j_first,live_first}),.m_last({j_last,live_last}),
        .m_sequence({j_sequence,live_sequence}),.m_resume({j_resume,live_resume}),
        .m_data({j_data,live_data}),.m_keep({j_keep,live_keep}),.m_tag({j_tag,live_tag}),
        .report_valid(ingress_report_valid),.report_ready(ingress_report_ready),
        .report_status(ingress_status),.report_tag(ingress_tag),.report_sequence(ingress_sequence),
        .epoch(journal_epoch),.next_sequence(journal_next),.earliest_sequence(journal_earliest),
        .retained_packets(),.resident_slots(),.exhausted(),.delivered_packets(),.gap_events(),.lost_packets(),.pause_ports({ALL_PORTS{1'b0}})
    );

    multicast_repair_coordinator #(
        .PEERS(PEERS),.ENTRIES(ENTRIES),.COALESCE_CYCLES(COALESCE_CYCLES),.MAX_BEATS(MAX_BEATS),
        .DATA_BYTES(DATA_BYTES),.SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),.SESSION_W(SESSION_W),.TAG_W(TAG_W)
    ) repair (.*);
endmodule

`default_nettype wire
