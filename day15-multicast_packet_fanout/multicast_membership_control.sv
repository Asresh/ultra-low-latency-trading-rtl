`timescale 1ns/1ps
`default_nettype none

// Apply a set of live cursor changes as one publication.
module multicast_membership_control #(
    parameter integer PORTS=3, SEQUENCE_W=48, EPOCH_W=16, VERSION_W=16, TAG_W=16,
    localparam integer PORT_W=$clog2(PORTS+1)
) (
    input wire clk,rst,
    input wire [EPOCH_W-1:0] journal_epoch,
    input wire [SEQUENCE_W-1:0] journal_next,journal_earliest,

    input wire c_valid,
    output wire c_ready,
    input wire [EPOCH_W-1:0] c_epoch,
    input wire [VERSION_W-1:0] c_version,
    input wire [PORTS-1:0] c_ports,c_enable,c_follow,
    input wire [PORTS*SEQUENCE_W-1:0] c_starts,
    input wire [TAG_W-1:0] c_tag,
    output wire result_valid,
    input wire result_ready,
    output logic [2:0] result_status,
    output logic [TAG_W-1:0] result_tag,
    output logic [VERSION_W-1:0] result_version,
    output logic [PORTS-1:0] result_ports,
    output logic [SEQUENCE_W-1:0] result_cutover,

    input wire checkpoint_valid,
    output wire checkpoint_ready,
    output wire snapshot_valid,
    input wire snapshot_ready,
    output logic [EPOCH_W-1:0] snapshot_epoch,
    output logic [VERSION_W-1:0] snapshot_version,
    output logic [SEQUENCE_W-1:0] snapshot_next,snapshot_earliest,
    output logic [PORTS-1:0] snapshot_members,
    output logic [PORTS*VERSION_W-1:0] snapshot_port_versions,
    output logic [PORTS*SEQUENCE_W-1:0] snapshot_cursors,

    output wire [PORTS-1:0] pause_ports,
    input wire [PORTS-1:0] m_valid,m_ready,m_last,m_gap,
    input wire [PORTS*SEQUENCE_W-1:0] m_sequence,m_resume,

    output wire cfg_valid,
    input wire cfg_ready,
    output wire [1:0] cfg_op,
    output wire [PORT_W-1:0] cfg_port,
    output wire [EPOCH_W-1:0] cfg_epoch,
    output wire [SEQUENCE_W-1:0] cfg_sequence,
    input wire cfg_report_valid,
    output wire cfg_report_ready,
    input wire [2:0] cfg_report_status,
    input wire [1:0] cfg_report_op,
    input wire [PORT_W-1:0] cfg_report_port,
    input wire cfg_report_enabled,
    input wire [SEQUENCE_W-1:0] cfg_report_cursor,

    output wire busy,faulted,
    output logic [VERSION_W-1:0] membership_version,
    output logic [PORTS-1:0] members,
    output wire [PORTS*VERSION_W-1:0] port_versions,
    output wire [PORTS*SEQUENCE_W-1:0] acknowledged_cursors
);
    localparam integer INDEX_W=PORTS>1 ? $clog2(PORTS) : 1;
    localparam logic [2:0] IDLE=0, DRAIN=1, SEND=2, WAIT_REPLY=3, BLOCKED=4;
    localparam logic [2:0] OK=0, EMPTY=1, BAD_EPOCH=2, STALE_VERSION=3, BAD_FIELDS=4,
                           FUTURE=5, EXHAUSTED=6, NATIVE_FAULT=7;
    localparam logic [1:0] REPLAY=1, DETACH=2;

    logic [2:0] state;
`ifdef FORMAL_MEMBERSHIP
    logic sampled=0;
`endif
    logic pending_result,pending_snapshot;
    logic [PORTS-1:0] affected,enabled,following,remaining;
    logic [PORTS*SEQUENCE_W-1:0] requested_starts;
    logic [SEQUENCE_W-1:0] cutover;
    logic [EPOCH_W-1:0] staged_epoch;
    logic [TAG_W-1:0] staged_tag;
    logic [INDEX_W-1:0] send_port,waiting_port;
    logic choose_found;
    logic bad_fields,future_cursor;
    logic [2:0] validation;

    assign busy=!rst && state!=IDLE && state!=BLOCKED;
    assign faulted=!rst && state==BLOCKED;
    assign result_valid=!rst && pending_result;
    assign c_ready=!rst && (state==IDLE || state==BLOCKED) && (!pending_result || result_ready);
    wire take_command=c_valid && c_ready;
    wire begin_change=take_command && validation==OK;
    assign pause_ports=rst ? '0 : state!=IDLE ? affected : begin_change ? c_ports : '0;
    assign snapshot_valid=!rst && pending_snapshot;
    assign checkpoint_ready=!rst && state==IDLE && !begin_change && (!pending_snapshot || snapshot_ready);

    always @* begin : validate
        bad_fields=((c_enable & ~c_ports)!=0 || (c_follow & ~c_enable)!=0);
        future_cursor=0;
        for(integer port=0;port<PORTS;port=port+1) begin
            if((!c_enable[port] || c_follow[port]) && c_starts[port*SEQUENCE_W+:SEQUENCE_W]!=0)
                bad_fields=1;
            if(c_enable[port] && !c_follow[port] && c_starts[port*SEQUENCE_W+:SEQUENCE_W]>journal_next)
                future_cursor=1;
        end
        validation=OK;
        if(state==BLOCKED)
            validation=NATIVE_FAULT;
        else if(c_epoch!=journal_epoch)
            validation=BAD_EPOCH;
        else if(c_version!=membership_version)
            validation=STALE_VERSION;
        else if(c_ports==0)
            validation=EMPTY;
        else if(bad_fields)
            validation=BAD_FIELDS;
        else if(future_cursor)
            validation=FUTURE;
        else if(&membership_version)
            validation=EXHAUSTED;
    end

    always @* begin : select_change
        {choose_found,send_port}='0;
        for(integer port=0;port<PORTS;port=port+1)
            if(!choose_found && remaining[port]) begin
                choose_found=1;
                send_port=INDEX_W'(port);
            end
    end

    wire [SEQUENCE_W-1:0] programmed_cursor [0:PORTS-1];
    assign cfg_valid=!rst && state==SEND && choose_found;
    assign cfg_report_ready=!rst && state==WAIT_REPLY;
    assign cfg_op=enabled[send_port] ? REPLAY : DETACH;
    assign cfg_port=PORT_W'(send_port);
    assign cfg_epoch=staged_epoch;
    assign cfg_sequence=programmed_cursor[send_port];
    wire cfg_transfer=cfg_valid && cfg_ready;
    wire take_reply=cfg_report_valid && cfg_report_ready;
    wire coherent=cfg_report_status==0 && cfg_report_port==PORT_W'(waiting_port) &&
                  cfg_report_enabled==enabled[waiting_port] && cfg_report_cursor==programmed_cursor[waiting_port] &&
                  cfg_report_op==(enabled[waiting_port] ? REPLAY : DETACH) && staged_epoch==journal_epoch;
    wire [PORTS-1:0] after_reply=remaining & ~(PORTS'(1)<<waiting_port);
    wire publish=take_reply && coherent && after_reply==0;
    wire [VERSION_W-1:0] new_version=membership_version+1'b1;

    for(genvar port=0;port<PORTS;port=port+1) begin : subscriptions
        logic [VERSION_W-1:0] version;
        logic [SEQUENCE_W-1:0] cursor;
        wire [SEQUENCE_W-1:0] delivered=m_sequence[port*SEQUENCE_W+:SEQUENCE_W];
        wire [SEQUENCE_W-1:0] resume=m_resume[port*SEQUENCE_W+:SEQUENCE_W];
        wire retire=m_valid[port] && m_ready[port] && m_last[port];
        assign programmed_cursor[port]=!enabled[port] ? '0 : following[port] ? cutover :
            requested_starts[port*SEQUENCE_W+:SEQUENCE_W];
        assign port_versions[port*VERSION_W+:VERSION_W]=version;
        assign acknowledged_cursors[port*SEQUENCE_W+:SEQUENCE_W]=cursor;
`ifdef FORMAL_MEMBERSHIP
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst)) begin
                if($past(m_valid[port] && !m_ready[port]))
                    assert($stable(version));
                if($past(publish && affected[port]))
                    assert(version==membership_version && cursor==$past(programmed_cursor[port]));
                else begin
                    assert($stable(version));
                    if($past(retire))
                        assert(cursor==($past(m_gap[port]) ? $past(resume) : $past(delivered)+1'b1));
                    else
                        assert($stable(cursor));
                end
            end
`endif
        always_ff @(posedge clk) begin
            if(rst) begin
                {version,cursor}<='0;
            end else if(publish && affected[port]) begin
                version<=new_version;
                cursor<=programmed_cursor[port];
            end else if(retire) begin
                cursor<=m_gap[port] ? resume : delivered+1'b1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            state<=IDLE;
            {pending_result,pending_snapshot,affected,enabled,following,remaining}<='0;
            {requested_starts,cutover,staged_epoch,staged_tag,waiting_port,membership_version,members}<='0;
            {result_status,result_tag,result_version,result_ports,result_cutover}<='0;
            {snapshot_epoch,snapshot_version,snapshot_next,snapshot_earliest,snapshot_members,
             snapshot_port_versions,snapshot_cursors}<='0;
        end else begin
            if(result_ready)
                pending_result<=0;
            if(snapshot_ready)
                pending_snapshot<=0;
            if(checkpoint_valid && checkpoint_ready) begin
                pending_snapshot<=1;
                {snapshot_epoch,snapshot_version,snapshot_next,snapshot_earliest,snapshot_members,
                 snapshot_port_versions,snapshot_cursors}<=
                    {journal_epoch,membership_version,journal_next,journal_earliest,members,
                     port_versions,acknowledged_cursors};
            end

            if(begin_change) begin
                state<=DRAIN;
                {affected,enabled,following,remaining}<={c_ports,c_enable,c_follow,c_ports};
                {requested_starts,staged_epoch,staged_tag}<={c_starts,c_epoch,c_tag};
            end else if(take_command) begin
                pending_result<=1;
                {result_status,result_tag,result_version,result_ports,result_cutover}<=
                    {validation,c_tag,membership_version,c_ports,{SEQUENCE_W{1'b0}}};
            end else if(state==DRAIN && (m_valid & affected)==0) begin
                state<=SEND;
                cutover<=journal_next;
            end else if(cfg_transfer) begin
                waiting_port<=send_port;
                state<=WAIT_REPLY;
            end else if(take_reply) begin
                if(!coherent) begin
                    state<=BLOCKED;
                    pending_result<=1;
                    {result_status,result_tag,result_version,result_ports,result_cutover}<=
                        {NATIVE_FAULT,staged_tag,membership_version,affected,cutover};
                end else if(publish) begin
                    state<=IDLE;
                    pending_result<=1;
                    membership_version<=new_version;
                    members<=(members & ~affected) | enabled;
                    {result_status,result_tag,result_version,result_ports,result_cutover}<=
                        {OK,staged_tag,new_version,affected,cutover};
                end else begin
                    remaining<=after_reply;
                    state<=SEND;
                end
            end
        end
    end
`ifdef FORMAL_MEMBERSHIP
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            if(state==SEND || state==WAIT_REPLY)
                assert((m_valid & affected)==0 && pause_ports==affected);
            if(state!=IDLE)
                assert(!checkpoint_ready);
            if($past(publish)) begin
                assert(membership_version==$past(membership_version)+1'b1 && membership_version!=0);
                assert(members==($past(members & ~affected) | $past(enabled)));
                assert(result_valid && result_status==OK);
            end else begin
                assert($stable(membership_version) && $stable(members));
            end
            if($past(result_valid && !result_ready))
                assert(result_valid && $stable({result_status,result_tag,result_version,result_ports,result_cutover}));
            if($past(snapshot_valid && !snapshot_ready))
                assert(snapshot_valid && $stable({snapshot_epoch,snapshot_version,snapshot_next,snapshot_earliest,
                          snapshot_members,snapshot_port_versions,snapshot_cursors}));
            if($past(checkpoint_valid && checkpoint_ready))
                assert(snapshot_valid && {snapshot_epoch,snapshot_version,snapshot_next,snapshot_earliest,
                          snapshot_members,snapshot_port_versions,snapshot_cursors}==
                       $past({journal_epoch,membership_version,journal_next,journal_earliest,members,
                              port_versions,acknowledged_cursors}));
            cover(publish && $countones(affected)>1);
            cover(state==DRAIN && |(affected & m_valid & ~m_ready) && |(m_valid & ~affected & m_ready));
            cover(snapshot_valid && snapshot_version!=0 && snapshot_members!=0);
            cover(result_valid && result_status==STALE_VERSION);
        end
    end
`endif
endmodule

`default_nettype wire
