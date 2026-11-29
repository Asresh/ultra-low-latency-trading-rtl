`timescale 1ns/1ps
`default_nettype none

module multicast_membership_journal #(
    parameter integer PORTS=3, RETAIN=6, MAX_BEATS=8, DATA_BYTES=4,
    parameter integer SEQUENCE_W=48, EPOCH_W=16, VERSION_W=16, TAG_W=16,
    localparam integer PORT_W=$clog2(PORTS+1),
    localparam integer DATA_W=DATA_BYTES*8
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
    output wire report_valid,
    input wire report_ready,
    output wire [2:0] report_status,
    output wire [TAG_W-1:0] report_tag,
    output wire [SEQUENCE_W-1:0] report_sequence,

    input wire c_valid,
    output wire c_ready,
    input wire [EPOCH_W-1:0] c_epoch,
    input wire [VERSION_W-1:0] c_version,
    input wire [PORTS-1:0] c_ports,c_enable,c_follow,
    input wire [PORTS*SEQUENCE_W-1:0] c_starts,
    input wire [TAG_W-1:0] c_tag,
    output wire result_valid,
    input wire result_ready,
    output wire [2:0] result_status,
    output wire [TAG_W-1:0] result_tag,
    output wire [VERSION_W-1:0] result_version,
    output wire [PORTS-1:0] result_ports,
    output wire [SEQUENCE_W-1:0] result_cutover,

    input wire checkpoint_valid,
    output wire checkpoint_ready,
    output wire snapshot_valid,
    input wire snapshot_ready,
    output wire [EPOCH_W-1:0] snapshot_epoch,
    output wire [VERSION_W-1:0] snapshot_version,
    output wire [SEQUENCE_W-1:0] snapshot_next,snapshot_earliest,
    output wire [PORTS-1:0] snapshot_members,
    output wire [PORTS*VERSION_W-1:0] snapshot_port_versions,
    output wire [PORTS*SEQUENCE_W-1:0] snapshot_cursors,

    output wire [PORTS-1:0] m_valid,m_last,m_gap,m_first,
    input wire [PORTS-1:0] m_ready,
    output wire [PORTS*SEQUENCE_W-1:0] m_sequence,m_resume,
    output wire [PORTS*DATA_W-1:0] m_data,
    output wire [PORTS*DATA_BYTES-1:0] m_keep,
    output wire [PORTS*TAG_W-1:0] m_tag,

    output wire busy,faulted,
    output wire [VERSION_W-1:0] membership_version,
    output wire [PORTS-1:0] members,pause_ports,
    output wire [PORTS*VERSION_W-1:0] port_versions,
    output wire [PORTS*SEQUENCE_W-1:0] acknowledged_cursors
);
    wire cfg_valid,cfg_ready,cfg_report_valid,cfg_report_ready,cfg_report_enabled;
    wire [1:0] cfg_op,cfg_report_op;
    wire [PORT_W-1:0] cfg_port,cfg_report_port;
    wire [EPOCH_W-1:0] cfg_epoch;
    wire [SEQUENCE_W-1:0] cfg_sequence,cfg_report_cursor;
    wire [2:0] cfg_report_status;

    multicast_membership_control #(
        .PORTS(PORTS),.SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),.VERSION_W(VERSION_W),.TAG_W(TAG_W)
    ) control (.*);

    multicast_replay_buffer #(
        .PORTS(PORTS),.RETAIN(RETAIN),.MAX_BEATS(MAX_BEATS),.DATA_BYTES(DATA_BYTES),
        .SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),.TAG_W(TAG_W),.ENABLE_PAUSE(1)
    ) journal (
        .epoch(journal_epoch),.next_sequence(journal_next),.earliest_sequence(journal_earliest),
        .cfg_tag(TAG_W'(0)),.cfg_report_tag(),.retained_packets(),.resident_slots(),.exhausted(),
        .delivered_packets(),.gap_events(),.lost_packets(),.*
    );
`ifdef FORMAL_MEMBERSHIP
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if(started && !rst && !$past(rst))
            assert(!faulted);
    end

    for(genvar port=0;port<PORTS;port=port+1) begin : stable_ports
        wire [1+3+2*SEQUENCE_W+DATA_W+DATA_BYTES+TAG_W+VERSION_W-1:0] offer={
            m_valid[port],m_last[port],m_first[port],m_gap[port],
            m_sequence[port*SEQUENCE_W+:SEQUENCE_W],m_resume[port*SEQUENCE_W+:SEQUENCE_W],
            m_data[port*DATA_W+:DATA_W],m_keep[port*DATA_BYTES+:DATA_BYTES],
            m_tag[port*TAG_W+:TAG_W],port_versions[port*VERSION_W+:VERSION_W]};
        always_ff @(posedge clk)
            if(started && !rst && !$past(rst) && $past(m_valid[port] && !m_ready[port]))
                assert(m_valid[port] && $stable(offer));
    end
`endif
endmodule

`default_nettype wire
