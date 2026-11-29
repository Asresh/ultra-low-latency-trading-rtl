`timescale 1ns/1ps
`default_nettype none

module tb_ouch_command_mailbox #(parameter integer PRODUCERS=3,DEPTH=3,ORDER_SLOTS=4);
    import ouch_wire_pkg::*;
    localparam integer GW=3,PW=$clog2(PRODUCERS+1),DW=$clog2(DEPTH+1);
    localparam integer CW=$bits(command_t),NW=$bits(notice_t),RW=67+GW;
    localparam integer CTL_W=1+3+8+PW+1+GW;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [PRODUCERS-1:0] s_valid='0,result_ready='0;
    wire [PRODUCERS-1:0] s_ready,result_valid;
    logic [PRODUCERS*CW-1:0] s_commands='0;
    logic [PRODUCERS*GW-1:0] s_generations='0;
    wire [PRODUCERS*RW-1:0] results;
    wire [PRODUCERS*(RW+1)-1:0] result_word;
    for(genvar p=0;p<PRODUCERS;p=p+1)
        assign result_word[p*(RW+1)+:RW+1]=result_valid[p] ? {result_valid[p],results[p*RW+:RW]} : '0;

    logic c_valid=0,ctl_ready=0;
    wire c_ready,ctl_valid,c_enable,ctl_enabled;
    wire [7:0] c_slot,ctl_slot,native_query_slot;
    wire [PW-1:0] c_owner,ctl_owner;
    wire [GW-1:0] c_expected_generation,ctl_generation;
    wire [2:0] ctl_status;
    logic [8+PW+GW:0] control_word='0;
    assign {c_slot,c_owner,c_enable,c_expected_generation}=control_word;
    wire [CTL_W-1:0] ctl_word=ctl_valid ? {ctl_valid,ctl_status,ctl_slot,ctl_owner,ctl_enabled,ctl_generation} : '0;

    logic native_slot_live=0,native_slot_pending=0,native_cmd_ready=0,native_notice_valid=0,notice_ready=0;
    logic [31:0] highest_order_ref=0;
    wire native_cmd_valid,native_notice_ready,notice_valid;
    command_t native_cmd;
    notice_t native_notice,notice;
    wire [CW:0] command_word=native_cmd_valid ? {native_cmd_valid,native_cmd} : '0;
    wire [NW:0] audit_word=notice_valid ? {notice_valid,notice} : '0;
    wire [ORDER_SLOTS-1:0] owned_slots;
    wire [ORDER_SLOTS*PW-1:0] slot_owners;
    wire [ORDER_SLOTS*GW-1:0] slot_generations;
    wire [PRODUCERS*DW-1:0] queue_depths;
    wire [1:0] phase;
    wire faulted;
    ouch_command_mailbox #(.PRODUCERS(PRODUCERS),.DEPTH(DEPTH),.ORDER_SLOTS(ORDER_SLOTS),.GENERATION_W(GW)) dut (.*);

    logic [PRODUCERS-1:0] expect_s,result_held='0;
    logic [PRODUCERS*(RW+1)-1:0] expect_r,last_r;
    logic expect_c,expect_a,expect_fault;
    logic [CTL_W-1:0] expect_ctl,last_ctl;
    logic [CW:0] expect_cmd,last_cmd;
    logic [NW:0] expect_notice,last_notice;
    logic [ORDER_SLOTS-1:0] expect_owned;
    logic [ORDER_SLOTS*PW-1:0] expect_owners;
    logic [ORDER_SLOTS*GW-1:0] expect_generations;
    logic [PRODUCERS*DW-1:0] expect_depth;
    logic [1:0] expect_phase;
    logic ctl_held=0,cmd_held=0,notice_held=0;
    integer cycles=0,native_intakes=0,notice_transfers=0,blocked_moves=0,correlation_failures=0;
    string tape;
    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing command mailbox tape");
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"cannot open command mailbox tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,s_valid,s_commands,s_generations,result_ready,c_valid,control_word,ctl_ready,
                native_slot_live,native_slot_pending,highest_order_ref,native_cmd_ready,
                native_notice_valid,native_notice,notice_ready,expect_s,expect_r,expect_c,expect_ctl,
                expect_cmd,expect_a,expect_notice,expect_owned,expect_owners,expect_generations,
                expect_depth,expect_phase,expect_fault);
            if(fields==28) begin
                #1;
                if({s_ready,result_word,c_ready,ctl_word,command_word,native_notice_ready,audit_word}!==
                   {expect_s,expect_r,expect_c,expect_ctl,expect_cmd,expect_a,expect_notice})
                    $fatal(1,"cycle %0d mailbox pins differ s=%h/%h results=%h/%h cmd=%h/%h",cycles,
                        s_ready,expect_s,result_word,expect_r,command_word,expect_cmd);
                if(!rst && {owned_slots,slot_owners,slot_generations,queue_depths,phase,faulted}!==
                           {expect_owned,expect_owners,expect_generations,expect_depth,expect_phase,expect_fault})
                    $fatal(1,"cycle %0d mailbox ownership or phase differs",cycles);
                if(!rst) begin
                    if((ctl_held && ctl_word!==last_ctl) || (cmd_held && command_word!==last_cmd) ||
                       (notice_held && audit_word!==last_notice))
                        $fatal(1,"shared mailbox offer changed under stall");
                    for(integer p=0;p<PRODUCERS;p=p+1) begin
                        if(result_held[p] && result_word[p*(RW+1)+:RW+1]!==last_r[p*(RW+1)+:RW+1])
                            $fatal(1,"per-producer result changed under stall");
                        if(result_valid[p] && result_ready[p] && results[p*RW+RW-1-:3]==6)
                            correlation_failures++;
                    end
                end
                {ctl_held,cmd_held,notice_held,result_held}={ctl_valid&&!ctl_ready,native_cmd_valid&&!native_cmd_ready,
                                                         notice_valid&&!notice_ready,result_valid&~result_ready};
                {last_ctl,last_cmd,last_notice,last_r}={ctl_word,command_word,audit_word,result_word};
                native_intakes+=int'(native_cmd_valid && native_cmd_ready);
                notice_transfers+=int'(notice_valid && notice_ready);
                blocked_moves+=int'(ctl_valid && ctl_ready && ctl_status==5);
                cycles++;
                @(negedge clk);
            end
        end while(fields==28);
        if(fields!=-1 || cycles<65 || native_intakes<2 || !blocked_moves || !correlation_failures)
            $fatal(1,"missing mailbox coverage %0d/%0d/%0d",native_intakes,blocked_moves,correlation_failures);
        $display("PASS mailbox %0d producers/%0d FIFO/%0d slots, %0d cycles, %0d native commands, %0d audit notices",
                 PRODUCERS,DEPTH,ORDER_SLOTS,cycles,native_intakes,notice_transfers);
        $finish;
    end
    initial begin #2000000; $fatal(1,"mailbox timeout"); end
endmodule

`default_nettype wire
