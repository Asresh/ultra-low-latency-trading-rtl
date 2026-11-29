`timescale 1ns/1ps
`default_nettype none

module tb_multicast_repair_journal #(
    parameter integer PEERS=3,ENTRIES=3,COALESCE_CYCLES=4,LIVE_PORTS=1,RETAIN=3
);
    localparam integer MAX_BEATS=3,DATA_BYTES=2,SEQUENCE_W=7,EPOCH_W=4,SESSION_W=6,TAG_W=8;
    localparam integer DATA_W=8*DATA_BYTES,LIVE_W=$clog2(LIVE_PORTS+1),PEER_W=$clog2(PEERS+1);
    localparam integer COUNT_W=$clog2(MAX_BEATS+1),QUEUED_W=$clog2(ENTRIES+1);
    localparam integer BEAT_W=DATA_W+DATA_BYTES+1+TAG_W;
    localparam integer HOST_W=2+LIVE_W+EPOCH_W+SEQUENCE_W+TAG_W;
    localparam integer INPUT_NACK_W=PEER_W+SESSION_W+EPOCH_W+SEQUENCE_W+TAG_W;
    localparam integer NACK_W=3+INPUT_NACK_W;
    localparam integer REPAIR_W=2+SESSION_W+EPOCH_W+2*SEQUENCE_W+2*TAG_W+
                               COUNT_W+MAX_BEATS*(DATA_W+DATA_BYTES);
    localparam integer CONFIG_W=3+2+LIVE_W+TAG_W+1+SEQUENCE_W;
    localparam integer LIVE_DATA_W=3+2*SEQUENCE_W+DATA_W+DATA_BYTES+TAG_W;
    localparam integer INGRESS_W=3+TAG_W+SEQUENCE_W;
    localparam SCAN={"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h ",
                     "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h"};

    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [EPOCH_W-1:0] reset_epoch=0;
    logic [SEQUENCE_W-1:0] reset_sequence=0;
    wire [EPOCH_W-1:0] journal_epoch;
    wire [SEQUENCE_W-1:0] journal_next,journal_earliest;
    logic s_valid=0,ingress_report_ready=0,live_cfg_valid=0,live_report_ready=0;
    logic [BEAT_W-1:0] beat=0;
    wire [DATA_W-1:0] s_data;
    wire [DATA_BYTES-1:0] s_keep;
    wire s_last,s_ready,ingress_report_valid,live_cfg_ready,live_report_valid;
    wire [TAG_W-1:0] s_tag,ingress_tag;
    wire [2:0] ingress_status;
    wire [SEQUENCE_W-1:0] ingress_sequence;
    logic [HOST_W-1:0] host=0;
    wire [1:0] live_cfg_op;
    wire [LIVE_W-1:0] live_cfg_port;
    wire [EPOCH_W-1:0] live_cfg_epoch;
    wire [SEQUENCE_W-1:0] live_cfg_sequence;
    wire [TAG_W-1:0] live_cfg_tag;
    wire [CONFIG_W-1:0] live_report;
    logic [LIVE_PORTS-1:0] live_ready=0;
    wire [LIVE_PORTS-1:0] live_valid,live_gap,live_first,live_last;
    wire [LIVE_PORTS*SEQUENCE_W-1:0] live_sequence,live_resume;
    wire [LIVE_PORTS*DATA_W-1:0] live_data;
    wire [LIVE_PORTS*DATA_BYTES-1:0] live_keep;
    wire [LIVE_PORTS*TAG_W-1:0] live_tag;

    logic [PEERS-1:0] peer_enabled=0,m_ready=0;
    logic [PEERS*SESSION_W-1:0] peer_sessions=0;
    logic n_valid=0,n_result_ready=0;
    logic [INPUT_NACK_W-1:0] nack=0;
    wire n_ready,n_result_valid;
    wire [PEER_W-1:0] n_peer;
    wire [SESSION_W-1:0] n_session;
    wire [EPOCH_W-1:0] n_epoch;
    wire [SEQUENCE_W-1:0] n_sequence;
    wire [TAG_W-1:0] n_tag;
    wire [NACK_W-1:0] n_result;
    wire [PEERS-1:0] m_valid,m_applicable;
    wire [PEERS*REPAIR_W-1:0] m_result;
    wire [QUEUED_W-1:0] queued;

    assign {s_data,s_keep,s_last,s_tag}=beat;
    assign {live_cfg_op,live_cfg_port,live_cfg_epoch,live_cfg_sequence,live_cfg_tag}=host;
    assign {n_peer,n_session,n_epoch,n_sequence,n_tag}=nack;
    wire [INGRESS_W-1:0] ingress_result={ingress_status,ingress_tag,ingress_sequence};
    wire [LIVE_PORTS*LIVE_DATA_W-1:0] live_payload;
    for(genvar port_id=0;port_id<LIVE_PORTS;port_id=port_id+1) begin : lanes
        assign live_payload[LIVE_DATA_W*port_id+:LIVE_DATA_W]=
            {live_gap[port_id],live_first[port_id],live_last[port_id],
             live_sequence[SEQUENCE_W*port_id+:SEQUENCE_W],live_resume[SEQUENCE_W*port_id+:SEQUENCE_W],
             live_data[DATA_W*port_id+:DATA_W],live_keep[DATA_BYTES*port_id+:DATA_BYTES],
             live_tag[TAG_W*port_id+:TAG_W]};
    end

    multicast_repair_journal #(
        .PEERS(PEERS),.ENTRIES(ENTRIES),.COALESCE_CYCLES(COALESCE_CYCLES),.LIVE_PORTS(LIVE_PORTS),.RETAIN(RETAIN),
        .MAX_BEATS(MAX_BEATS),.DATA_BYTES(DATA_BYTES),.SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),
        .SESSION_W(SESSION_W),.TAG_W(TAG_W)
    ) dut (.*);

    wire [2:0] nack_status=n_result[NACK_W-1-:3];
    wire private_seek=dut.seek_valid;
    wire private_data=dut.j_valid && !dut.j_gap;
    wire private_gap=dut.j_valid && dut.j_gap;
    wire [SEQUENCE_W-1:0] repair_sequence=dut.seek_sequence;
    wire [1:0] repair_code=m_result[REPAIR_W-1-:2];
    wire [SEQUENCE_W-1:0] repair_resume=m_result[REPAIR_W-3-SESSION_W-EPOCH_W-SEQUENCE_W-:SEQUENCE_W];

    initial begin
        string vectors,wave;
        integer fd,fields,cycles,repaired,revoked,live_frames,seeks,misses;
        logic want_s,want_ir,want_host,want_hr,want_n,want_nr;
        logic [INGRESS_W-1:0] want_input_reply;
        logic [CONFIG_W-1:0] want_host_reply,last_host_reply;
        logic [LIVE_PORTS-1:0] want_l;
        logic [LIVE_PORTS*LIVE_DATA_W-1:0] want_live;
        logic [EPOCH_W-1:0] want_epoch;
        logic [SEQUENCE_W-1:0] want_next,want_earliest;
        logic [NACK_W-1:0] want_nack,last_nack;
        logic [PEERS-1:0] want_v,want_a,held,revoked_held;
        logic [PEERS*REPAIR_W-1:0] want_result,last_result;
        logic [QUEUED_W-1:0] want_queued;
        logic held_nack,held_host;
        if(!$value$plusargs("vectors=%s",vectors)) $fatal(1,"missing repair vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_multicast_repair_journal);
        end
        fd=$fopen(vectors,"r");
        if(!fd) $fatal(1,"could not open repair vectors");
        {cycles,repaired,revoked,live_frames,seeks,misses,held,revoked_held,held_nack,held_host}='0;
        @(negedge clk);
        fields=$fscanf(fd,SCAN,rst,reset_epoch,reset_sequence,s_valid,beat,ingress_report_ready,
                     live_cfg_valid,host,live_report_ready,live_ready,peer_enabled,peer_sessions,n_valid,nack,n_result_ready,m_ready,
                     want_s,want_ir,want_input_reply,want_host,want_hr,want_host_reply,want_l,want_live,want_epoch,want_next,
                     want_earliest,want_n,want_nr,want_nack,want_v,want_a,want_result,want_queued);
        while(fields==34) begin
            @(posedge clk);
            if({s_ready,ingress_report_valid,live_cfg_ready,live_report_valid,live_valid,n_ready,n_result_valid,m_valid,m_applicable}
               !=={want_s,want_ir,want_host,want_hr,want_l,want_n,want_nr,want_v,want_a} ||
               (ingress_report_valid && ingress_result!==want_input_reply) ||
               (live_report_valid && live_report!==want_host_reply) ||
               (n_result_valid && n_result!==want_nack) || m_result!==want_result || live_payload!==want_live ||
               (!rst && {journal_epoch,journal_next,journal_earliest,queued}!=={want_epoch,want_next,want_earliest,want_queued}))
                $fatal(1,"repair cycle %0d got m=%h/%h/%h want %h/%h/%h; nack %h/%h host %h/%h live %h/%h",
                       cycles,m_valid,m_applicable,m_result,want_v,want_a,want_result,n_result,want_nack,
                       live_report,want_host_reply,live_payload,want_live);
            for(integer peer=0;peer<PEERS;peer=peer+1) begin
                if(!rst && held[peer] && (!m_valid[peer] ||
                   m_result[peer*REPAIR_W+:REPAIR_W]!==last_result[peer*REPAIR_W+:REPAIR_W]))
                    $fatal(1,"held repair record changed");
                if(!rst && revoked_held[peer] && m_applicable[peer])
                    $fatal(1,"old session revived after fencing");
                if(m_valid[peer] && m_ready[peer]) begin
                    if(m_applicable[peer]) begin
                        repaired++;
                        if(m_result[(peer+1)*REPAIR_W-1-:2]==1) misses++;
                    end else revoked++;
                end
            end
            if(!rst && held_nack && (!n_result_valid || n_result!==last_nack))
                $fatal(1,"held NACK result changed");
            if(!rst && held_host && (!live_report_valid || live_report!==last_host_reply))
                $fatal(1,"held host result changed");
            held=m_valid & ~m_ready;
            revoked_held=held & ~m_applicable;
            held_nack=n_result_valid && !n_result_ready;
            held_host=live_report_valid && !live_report_ready;
            {last_result,last_nack,last_host_reply}={m_result,n_result,live_report};
            live_frames+=$countones(live_valid & live_last & ~live_gap & live_ready);
            seeks+=int'(dut.seek_valid && dut.seek_ready);
            cycles++;
            @(negedge clk);
            fields=$fscanf(fd,SCAN,rst,reset_epoch,reset_sequence,s_valid,beat,ingress_report_ready,
                         live_cfg_valid,host,live_report_ready,live_ready,peer_enabled,peer_sessions,n_valid,nack,n_result_ready,m_ready,
                         want_s,want_ir,want_input_reply,want_host,want_hr,want_host_reply,want_l,want_live,want_epoch,want_next,
                         want_earliest,want_n,want_nr,want_nack,want_v,want_a,want_result,want_queued);
        end
        if(fields>0 || !$feof(fd) || !seeks || !repaired || !live_frames)
            $fatal(1,"incomplete native repair scenario");
        $display("PASS repair peers=%0d cycles=%0d seeks=%0d qualified=%0d misses=%0d waived=%0d live=%0d",
                  PEERS,cycles,seeks,repaired,misses,revoked,live_frames);
        $fclose(fd);
        $finish;
    end
endmodule

`default_nettype wire
