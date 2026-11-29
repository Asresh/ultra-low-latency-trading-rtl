`timescale 1ns/1ps
`default_nettype none

module tb_drop_copy_evidence_gate #(
    parameter integer NAMESPACES=3, DEPTH=4
);
    localparam integer NS_W=$clog2(NAMESPACES+1), GW=4, SW=8, STREAMS=2*NAMESPACES;
    localparam integer INPUT_W=NS_W+GW+SW+163, NATIVE_W=1+NS_W+163;
    localparam integer REPORT_W=4+NS_W+GW+SW*2+326, CTL_W=1+3+NS_W+1+16+GW+2*SW;
    localparam integer CMD_W=NS_W+1+2*GW+SW+16;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [1:0] s_valid=0,o_ready=0,report_ready=0;
    wire [1:0] s_ready,o_valid,report_valid;
    wire [2*NS_W-1:0] s_namespaces,o_namespaces;
    wire [2*GW-1:0] s_generations;
    wire [2*SW-1:0] s_sequences;
    wire [147:0] s_keys,o_keys;
    wire [177:0] s_payloads,o_payloads;
    wire [2*REPORT_W-1:0] report_words;
    logic [2*INPUT_W-1:0] source_word='0;
    wire [2*NATIVE_W-1:0] native_word;
    wire [2*(REPORT_W+1)-1:0] reports;
    for(genvar lane=0;lane<2;lane=lane+1) begin : offer_views
        assign {s_namespaces[lane*NS_W+:NS_W],s_generations[lane*GW+:GW],s_sequences[lane*SW+:SW],
                s_keys[lane*74+:74],s_payloads[lane*89+:89]}=source_word[lane*INPUT_W+:INPUT_W];
        assign native_word[lane*NATIVE_W+:NATIVE_W]=o_valid[lane] ?
            {o_valid[lane],o_namespaces[lane*NS_W+:NS_W],o_keys[lane*74+:74],o_payloads[lane*89+:89]} : '0;
        assign reports[lane*(REPORT_W+1)+:REPORT_W+1]=report_valid[lane] ?
            {report_valid[lane],report_words[lane*REPORT_W+:REPORT_W]} : '0;
    end
    logic c_valid=0,ctl_ready=0;
    wire c_ready,ctl_valid,c_source,ctl_source;
    wire [NS_W-1:0] c_namespace,ctl_namespace;
    wire [GW-1:0] c_expected_generation,c_new_generation,ctl_generation;
    wire [SW-1:0] c_start,ctl_next,ctl_earliest;
    wire [15:0] c_tag,ctl_tag;
    wire [2:0] ctl_status;
    logic [CMD_W-1:0] command_word='0;
    assign {c_namespace,c_source,c_expected_generation,c_new_generation,c_start,c_tag}=command_word;
    wire [CTL_W-1:0] control_word=ctl_valid ?
        {ctl_valid,ctl_status,ctl_namespace,ctl_source,ctl_tag,ctl_generation,ctl_next,ctl_earliest} : '0;
    wire [STREAMS-1:0] quarantined,replay_required;
    wire [STREAMS*GW-1:0] generations;
    wire [STREAMS*SW-1:0] committed_next,socket_next,required_start;
    drop_copy_evidence_gate #(
        .NAMESPACES(NAMESPACES),.DEPTH(DEPTH),.GENERATION_W(GW),.SEQUENCE_W(SW)
    ) dut (.*);

    logic [1:0] expect_s,held_o=0,held_reports=0;
    logic expect_c,held_ctl=0;
    logic [2*NATIVE_W-1:0] expect_native,last_native;
    logic [2*(REPORT_W+1)-1:0] expect_reports,last_reports;
    logic [CTL_W-1:0] expect_ctl,last_ctl;
    logic [STREAMS-1:0] expect_quarantine,expect_replay;
    logic [STREAMS*GW-1:0] expect_generations;
    logic [STREAMS*SW-1:0] expect_next,expect_socket,expect_required;
    integer cycles=0,native_intakes=0,conflicts=0,verified=0,missed_verification=0;
    string tape,wave;

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"need evidence gate tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_drop_copy_evidence_gate);
        end
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"can't open evidence gate tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,c_valid,command_word,ctl_ready,s_valid,source_word,report_ready,o_ready,
                expect_s,expect_native,expect_reports,expect_c,expect_ctl,expect_quarantine,
                expect_replay,expect_generations,expect_next,expect_socket,expect_required);
            if(fields==19) begin
                #1;
                if({s_ready,native_word,reports,c_ready,control_word}!==
                   {expect_s,expect_native,expect_reports,expect_c,expect_ctl})
                    $fatal(1,"cycle %0d evidence pins differ: s %b/%b native %h/%h control %h/%h",
                           cycles,s_ready,expect_s,native_word,expect_native,control_word,expect_ctl);
                if(!rst && {quarantined,replay_required,generations,committed_next,socket_next,required_start}!==
                           {expect_quarantine,expect_replay,expect_generations,expect_next,expect_socket,expect_required})
                    $fatal(1,"cycle %0d per-source cursor/fence mismatch",cycles);
                if(!rst) begin
                    if(held_ctl && control_word!==last_ctl)
                        $fatal(1,"changed held control receipt");
                    for(integer lane=0;lane<2;lane=lane+1) begin
                        if(held_o[lane] && native_word[lane*NATIVE_W+:NATIVE_W]!==last_native[lane*NATIVE_W+:NATIVE_W])
                            $fatal(1,"control changed a pending native offer");
                        if(held_reports[lane] &&
                           reports[lane*(REPORT_W+1)+:REPORT_W+1]!==last_reports[lane*(REPORT_W+1)+:REPORT_W+1])
                            $fatal(1,"changed held evidence receipt");
                        if(report_valid[lane] && report_ready[lane]) begin
                            conflicts+=int'(report_words[lane*REPORT_W+REPORT_W-1-:4]==3);
                            verified+=int'(report_words[lane*REPORT_W+REPORT_W-1-:4]==1);
                        end
                    end
                end
                {held_o,held_reports,held_ctl}={o_valid & ~o_ready,report_valid & ~report_ready,ctl_valid && !ctl_ready};
                {last_native,last_reports,last_ctl}={native_word,reports,control_word};
                native_intakes+=$countones(o_valid & o_ready);
                missed_verification+=int'(ctl_valid && ctl_ready && ctl_status==5);
                cycles++;
                @(negedge clk);
            end
        end while(fields==19);
        if(fields!=-1 || cycles<65 || native_intakes<5 || !conflicts || !verified || !missed_verification)
            $fatal(1,"missing evidence coverage; forwards=%0d conflicts=%0d verified=%0d fence=%0d",
                   native_intakes,conflicts,verified,missed_verification);
        $display("PASS evidence %0d namespaces/%0d retained, %0d cycles, %0d native intakes, %0d conflicts, %0d verified replays",
                 NAMESPACES,DEPTH,cycles,native_intakes,conflicts,verified);
        $finish;
    end

    initial begin #2000000; $fatal(1,"evidence comparison timed out"); end
endmodule

`default_nettype wire
