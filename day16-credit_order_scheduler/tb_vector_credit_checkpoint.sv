`timescale 1ns/1ps
`default_nettype none

module tb_vector_credit_checkpoint #(parameter integer LANES=3,SLOTS=7);
    localparam integer DESC_W=4,BYTE_W=8,GEN_W=3,RUN_W=5,ID_W=10,DRAIN_MAX=4;
    localparam integer LANE_W=$clog2(LANES+1),SLOT_W=$clog2(SLOTS+1);
    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W;
    localparam integer SUM_D_W=DESC_W+SLOT_W,SUM_B_W=BYTE_W+SLOT_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic cp_valid=0,image_ready=0,done_ready=0,ledger_drained=0;
    wire cp_ready,image_valid,done_valid,checkpoint_paused,image_last;
    logic [ID_W-1:0] cp_id;
    wire [ID_W-1:0] image_id,done_id;
    wire [SLOT_W-1:0] inspect_slot,image_slot;
    logic [ROW_W-1:0] live_rows [0:SLOTS-1];
    wire [ROW_W-1:0] inspect_row=live_rows[inspect_slot];
    wire [ROW_W-1:0] image_row;
    logic [DESC_W-1:0] used_port_descriptors;
    logic [BYTE_W-1:0] used_port_bytes;
    logic [LANES*DESC_W-1:0] used_lane_descriptors;
    logic [LANES*BYTE_W-1:0] used_lane_bytes;
    wire [DESC_W-1:0] done_native_d;
    wire [BYTE_W-1:0] done_native_b;
    wire [SUM_D_W-1:0] done_sum_d;
    wire [SUM_B_W-1:0] done_sum_b;
    wire [2:0] done_status;
    wire [SLOTS-1:0] done_live,done_bad_rows;
    wire [LANES-1:0] done_bad_lanes;
    wire [1:0] done_bad_port;
    wire [31:0] done_crc32;
    vector_credit_checkpoint #(.LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.ID_W(ID_W),.DRAIN_MAX(DRAIN_MAX)) dut (.*);
    `include "vector_checkpoint_check.svh"

    logic [RECEIPT_W-1:0] expected;
    logic [ROW_W-1:0] expected_rows [0:SLOTS-1];
    logic [4:0] verdicts=0;
    integer file,fields,id,delay,has_rows;
    string tape;
    initial begin
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing checkpoint fault tape");
        file=$fopen(tape,"r");
        if(!file) $fatal(1,"cannot read checkpoint fault tape");
        repeat(2) @(negedge clk);
        rst=0;
        do begin
            fields=$fscanf(file,"%h %h %h %h %h %h %h %h\n",id,delay,used_port_descriptors,
                           used_port_bytes,used_lane_descriptors,used_lane_bytes,expected,has_rows);
            if(fields==8) begin
                if(has_rows)
                    for(integer row=0;row<SLOTS;row++) begin
                        if($fscanf(file,"%h",expected_rows[row])!=1)
                            $fatal(1,"truncated checkpoint row tape");
                        live_rows[row]=expected_rows[row];
                    end
                ledger_drained=0;
                arm(id,has_rows!=0 || delay==DRAIN_MAX);
                repeat(delay) @(negedge clk);
                ledger_drained=1;
                if(has_rows) begin
                    while(!image_valid) @(negedge clk);
                    // Hardware resumes live updates once the complete shadow is owned.
                    for(integer row=0;row<SLOTS;row++) live_rows[row]=~live_rows[row];
                    {used_port_descriptors,used_port_bytes,used_lane_descriptors,used_lane_bytes}='1;
                    for(integer row=0;row<SLOTS;row++)
                        take_row(id,row,(id+row)%4,expected_rows[row]);
                end
                while(!done_valid) @(negedge clk);
                verdicts[done_status]=1;
                take_receipt(expected,id%5);
            end
        end while(fields==8);
        if(!$feof(file) || checked_receipts!=160 || verdicts!='1)
            $fatal(1,"incomplete checkpoint fault coverage %h, reports %0d, last scanf %0d",
                   verdicts,checked_receipts,fields);
        $fclose(file);
        $display("PASS checkpoint independent %0d lanes/%0d slots, %0d reports and %0d rows",
                 LANES,SLOTS,checked_receipts,checked_rows);
        $finish;
    end
    initial begin
        #200000;
        $fatal(1,"checkpoint fault watchdog");
    end
endmodule

`default_nettype wire
