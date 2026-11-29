`timescale 1ns/1ps
`default_nettype none

module tb_eth_ip_flow_rules #(
    parameter integer ROWS=8,
    parameter integer QUEUES=8
);
    bit clk=0,rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0,commit_valid=0,ipv6=0;
    logic [2:0] cfg_row=0;
    logic [383:0] cfg_rule=0;
    logic [127:0] source_address=0,destination_address=0;
    logic [15:0] source_port=0,destination_port=0;
    logic [1:0] vlan_depth=0;
    logic [11:0] outer_vid=0,inner_vid=0;
    wire cfg_ready,commit_ready,cfg_error,match_valid,match_drop;
    wire [2:0] active_epoch,match_row;
    wire [3:0] match_queue;
    wire [31:0] flow_hash;
    eth_ip_flow_rules #(.ROWS(ROWS),.QUEUES(QUEUES),.EPOCH_W(3)) dut (.*);
    logic exp_error,exp_valid,exp_drop;
    logic [2:0] exp_epoch,exp_row;
    logic [3:0] exp_queue;
    logic [31:0] exp_hash;
    integer seen=0, matched=0, dropped=0, bad=0;
    string file_path;

    initial begin
        integer fd,n;
        if (!$value$plusargs("vectors=%s",file_path))
            $fatal(1,"supply +vectors");
        fd=$fopen(file_path,"r");
        if (!fd) $fatal(1,"could not open policy vectors");
        while (!$feof(fd)) begin
            @(negedge clk);
            n=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                      rst,cfg_valid,cfg_row,cfg_rule,commit_valid,ipv6,source_address,destination_address,
                      source_port,destination_port,vlan_depth,outer_vid,inner_vid,
                      exp_error,exp_epoch,exp_valid,exp_drop,exp_row,exp_queue,exp_hash);
            if (n!=20) $fatal(1,"short policy vector row %0d",seen);
            #1;
            if (cfg_ready !== (!rst && !commit_valid) || commit_ready !== !rst)
                $fatal(1,"policy command priority changed");
            if (!rst) begin
                if ({cfg_error,active_epoch,match_valid,match_drop,match_row,match_queue,flow_hash} !==
                    {exp_error,exp_epoch,exp_valid,exp_drop,exp_row,exp_queue,exp_hash})
                    $fatal(1,"policy oracle edge %0d mismatch",seen);
                if (match_valid) matched++;
                if (match_drop) dropped++;
                if (cfg_error) bad++;
            end
            seen++;
        end
        $fclose(fd);
        if (matched<20 || bad<10) $fatal(1,"insufficient policy coverage");
        $display("PASS policy differential: %0d edges, %0d matches, %0d drops, %0d rejected commands",
                 seen,matched,dropped,bad);
        $finish;
    end
endmodule
`default_nettype wire
