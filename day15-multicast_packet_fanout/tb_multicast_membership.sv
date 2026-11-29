`timescale 1ns/1ps
`default_nettype none

module tb_multicast_membership #(
    parameter integer PORTS=3, RETAIN=4
);
    localparam integer MAX_BEATS=3, DATA_BYTES=2, SEQUENCE_W=8, EPOCH_W=4, VERSION_W=4, TAG_W=8;
    localparam integer DATA_W=DATA_BYTES*8;
    localparam integer CMD_W=EPOCH_W+VERSION_W+3*PORTS+PORTS*SEQUENCE_W+TAG_W;
    localparam integer RESULT_W=1+3+TAG_W+VERSION_W+PORTS+SEQUENCE_W;
    localparam integer SNAPSHOT_W=1+EPOCH_W+VERSION_W+2*SEQUENCE_W+PORTS*(1+VERSION_W+SEQUENCE_W);
    localparam integer REPORT_W=1+3+TAG_W+SEQUENCE_W;
    localparam integer EVENT_W=4+2*SEQUENCE_W+9*DATA_BYTES+TAG_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [EPOCH_W-1:0] reset_epoch='0;
    logic [SEQUENCE_W-1:0] reset_sequence='0;
    wire [EPOCH_W-1:0] journal_epoch,snapshot_epoch;
    wire [SEQUENCE_W-1:0] journal_next,journal_earliest,snapshot_next,snapshot_earliest;

    logic s_valid=0,report_ready=0;
    wire s_ready,s_last,report_valid;
    wire [DATA_W-1:0] s_data;
    wire [DATA_BYTES-1:0] s_keep;
    wire [TAG_W-1:0] s_tag,report_tag;
    wire [2:0] report_status;
    wire [SEQUENCE_W-1:0] report_sequence;
    logic [DATA_W+DATA_BYTES+TAG_W:0] source_word='0;
    assign {s_data,s_keep,s_last,s_tag}=source_word;
    wire [REPORT_W-1:0] ingress_word=report_valid ? {report_valid,report_status,report_tag,report_sequence} : '0;

    logic c_valid=0,result_ready=0;
    wire c_ready,result_valid;
    wire [EPOCH_W-1:0] c_epoch;
    wire [VERSION_W-1:0] c_version,result_version,membership_version,snapshot_version;
    wire [PORTS-1:0] c_ports,c_enable,c_follow,result_ports,members,pause_ports,snapshot_members;
    wire [PORTS*SEQUENCE_W-1:0] c_starts,acknowledged_cursors,snapshot_cursors,m_sequence,m_resume;
    wire [PORTS*VERSION_W-1:0] port_versions,snapshot_port_versions;
    wire [TAG_W-1:0] c_tag,result_tag;
    wire [2:0] result_status;
    wire [SEQUENCE_W-1:0] result_cutover;
    logic [CMD_W-1:0] command_word='0;
    assign {c_epoch,c_version,c_ports,c_enable,c_follow,c_starts,c_tag}=command_word;
    wire [RESULT_W-1:0] result_word=result_valid ?
        {result_valid,result_status,result_tag,result_version,result_ports,result_cutover} : '0;

    logic checkpoint_valid=0,snapshot_ready=0;
    wire checkpoint_ready,snapshot_valid,busy,faulted;
    wire [SNAPSHOT_W-1:0] snapshot_word=snapshot_valid ?
        {snapshot_valid,snapshot_epoch,snapshot_version,snapshot_next,snapshot_earliest,
         snapshot_members,snapshot_port_versions,snapshot_cursors} : '0;
    logic [PORTS-1:0] m_ready='0;
    wire [PORTS-1:0] m_valid,m_gap,m_first,m_last;
    wire [PORTS*DATA_W-1:0] m_data;
    wire [PORTS*DATA_BYTES-1:0] m_keep;
    wire [PORTS*TAG_W-1:0] m_tag;
    wire [PORTS*EVENT_W-1:0] output_word;
    for(genvar port=0;port<PORTS;port=port+1) begin : output_ports
        assign output_word[port*EVENT_W+:EVENT_W]={m_valid[port],m_gap[port],m_first[port],m_last[port],
            m_sequence[port*SEQUENCE_W+:SEQUENCE_W],m_resume[port*SEQUENCE_W+:SEQUENCE_W],
            m_data[port*DATA_W+:DATA_W],m_keep[port*DATA_BYTES+:DATA_BYTES],m_tag[port*TAG_W+:TAG_W]};
    end

    multicast_membership_journal #(
        .PORTS(PORTS),.RETAIN(RETAIN),.MAX_BEATS(MAX_BEATS),.DATA_BYTES(DATA_BYTES),
        .SEQUENCE_W(SEQUENCE_W),.EPOCH_W(EPOCH_W),.VERSION_W(VERSION_W),.TAG_W(TAG_W)
    ) dut (.*);

    logic expect_c,expect_s,expect_cp,expect_busy;
    logic [RESULT_W-1:0] expect_result,last_result;
    logic [SNAPSHOT_W-1:0] expect_snapshot,last_snapshot;
    logic [REPORT_W-1:0] expect_ingress,last_ingress;
    logic [PORTS*EVENT_W-1:0] expect_output,last_output;
    logic [PORTS*VERSION_W-1:0] expect_versions,last_versions;
    logic [PORTS-1:0] expect_paused,expect_members,held_ports='0;
    logic [VERSION_W-1:0] expect_version;
    logic [PORTS*SEQUENCE_W-1:0] expect_cursors;
    logic [EPOCH_W-1:0] expect_epoch;
    logic [SEQUENCE_W-1:0] expect_next,expect_earliest;
    logic result_held=0,snapshot_held=0,ingress_held=0;
    integer cycles=0,changes=0,preexisting=0,unaffected=0,snapshots=0,restored=0;
    logic [EPOCH_W-1:0] archive_epoch;
    logic [SEQUENCE_W-1:0] archive_next,archive_earliest;
    logic [PORTS-1:0] archive_members;
    logic [PORTS*SEQUENCE_W-1:0] archive_cursors;
    string tape,wave;

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing membership tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_multicast_membership);
        end
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"cannot open membership tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,reset_epoch,reset_sequence,c_valid,command_word,result_ready,checkpoint_valid,snapshot_ready,
                s_valid,source_word,report_ready,m_ready,expect_c,expect_s,expect_cp,expect_result,expect_snapshot,
                expect_ingress,expect_output,expect_paused,expect_version,expect_members,expect_busy,expect_versions,
                expect_cursors,expect_epoch,expect_next,expect_earliest);
            if(fields==28) begin
                #1;
                if({c_ready,s_ready,checkpoint_ready,result_word,snapshot_word,ingress_word,output_word,pause_ports,busy,faulted}!==
                   {expect_c,expect_s,expect_cp,expect_result,expect_snapshot,expect_ingress,expect_output,expect_paused,
                    expect_busy,1'b0})
                    $fatal(1,"cycle %0d output mismatch: beats %h/%h result %h/%h snapshot %h/%h",
                           cycles,output_word,expect_output,result_word,expect_result,snapshot_word,expect_snapshot);
                if(!rst && {membership_version,members,port_versions,acknowledged_cursors,journal_epoch,journal_next,journal_earliest}!==
                           {expect_version,expect_members,expect_versions,expect_cursors,expect_epoch,expect_next,expect_earliest})
                    $fatal(1,"cycle %0d membership, cursor or retained journal mismatch",cycles);
                if(!rst) begin
                    if((result_held && last_result!==result_word) || (snapshot_held && last_snapshot!==snapshot_word) ||
                       (ingress_held && last_ingress!==ingress_word))
                        $fatal(1,"control or ingress receipt changed while held");
                    for(integer port=0;port<PORTS;port=port+1) begin
                        if(held_ports[port] && {output_word[port*EVENT_W+:EVENT_W],port_versions[port*VERSION_W+:VERSION_W]}!==
                           {last_output[port*EVENT_W+:EVENT_W],last_versions[port*VERSION_W+:VERSION_W]})
                            $fatal(1,"membership changed an offered packet or gap");
                        if(m_valid[port] && m_ready[port] && m_last[port] && |pause_ports) begin
                            if(pause_ports[port]) preexisting++;
                            else unaffected++;
                        end
                    end
                end
                {last_result,last_snapshot,last_ingress,last_output,last_versions}=
                    {result_word,snapshot_word,ingress_word,output_word,port_versions};
                result_held=result_valid && !result_ready;
                snapshot_held=snapshot_valid && !snapshot_ready;
                ingress_held=report_valid && !report_ready;
                held_ports=m_valid & ~m_ready;
                changes=changes+int'(result_valid && result_ready && result_status==0);
                restored=restored+int'(result_valid && result_ready && result_status==0 && result_tag==8'h21);
                if(snapshot_valid && snapshot_ready) begin
                    snapshots++;
                    {archive_epoch,archive_next,archive_earliest,archive_members,archive_cursors}=
                        {snapshot_epoch,snapshot_next,snapshot_earliest,snapshot_members,snapshot_cursors};
                end
                if(cycles<145 && c_valid && c_ready && c_tag==8'h21) begin
                    if({c_ports,c_enable,c_follow}!=={archive_members,archive_members,{PORTS{1'b0}}} ||
                       journal_epoch!==archive_epoch+1'b1 || journal_next!==archive_next ||
                       journal_earliest!==archive_earliest)
                        $fatal(1,"restored membership does not match transferred checkpoint boundary");
                    for(integer port=0;port<PORTS;port=port+1)
                        if(c_starts[port*SEQUENCE_W+:SEQUENCE_W]!==
                           (archive_members[port] ? archive_cursors[port*SEQUENCE_W+:SEQUENCE_W] : {SEQUENCE_W{1'b0}}))
                            $fatal(1,"restored port %0d used a cursor outside its checkpoint",port);
                end
                cycles++;
                @(negedge clk);
            end
        end while(fields==28);
        if(fields!=-1 || cycles<145 || changes<4 || !snapshots || !preexisting || !restored || (PORTS>2 && !unaffected))
            $fatal(1,"missing migration/restore coverage %0d/%0d/%0d/%0d/%0d",
                   changes,snapshots,preexisting,unaffected,restored);
        $display("PASS native membership %0d ports/%0d retained, %0d cycles, %0d changes, %0d snapshots, %0d drains, %0d unrelated deliveries",
                 PORTS,RETAIN,cycles,changes,snapshots,preexisting,unaffected);
        $finish;
    end

    initial begin #2000000; $fatal(1,"native membership timed out"); end
endmodule

`default_nettype wire
