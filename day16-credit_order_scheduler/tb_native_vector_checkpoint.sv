`timescale 1ns/1ps
`default_nettype none

module tb_native_vector_checkpoint;
    localparam integer LANES=2,SLOTS=4,ID_W=10,DRAIN_MAX=4;
    localparam integer DESC_W=4,BYTE_W=8,GEN_W=3,RUN_W=5,DATA_W=32;
    localparam integer LANE_W=$clog2(LANES+1),SLOT_W=$clog2(SLOTS+1);
    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W;
    localparam integer SUM_D_W=DESC_W+SLOT_W,SUM_B_W=BYTE_W+SLOT_W;
    localparam integer GRANT_W=3+SLOT_W+LANE_W+RUN_W+GEN_W+DESC_W+BYTE_W+16+DATA_W+4;
    localparam integer ACK_W=3+SLOT_W+RUN_W+GEN_W+16+DESC_W+BYTE_W+1;

    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic s_valid=0,g_ready=0,r_valid=0,a_ready=0;
    wire s_ready,g_valid,r_ready,a_valid,a_closed;
    wire [2:0] g_status,a_status;
    logic [SLOT_W-1:0] s_slot,r_slot;
    wire [SLOT_W-1:0] g_slot,a_slot;
    logic [LANE_W-1:0] s_lane;
    wire [LANE_W-1:0] g_lane;
    logic [RUN_W-1:0] s_run,r_run;
    wire [RUN_W-1:0] g_run,a_run;
    logic [GEN_W-1:0] r_generation;
    wire [GEN_W-1:0] g_generation,a_generation;
    logic [DESC_W-1:0] s_descriptors,r_descriptor_total;
    logic [BYTE_W-1:0] s_bytes,r_byte_total;
    logic [15:0] s_tag,r_tag;
    logic [DATA_W-1:0] s_payload;
    logic [1:0] r_mask;
    wire [DESC_W-1:0] g_descriptors,a_released_descriptors,used_port_descriptors;
    wire [BYTE_W-1:0] g_bytes,a_released_bytes,used_port_bytes;
    wire [15:0] g_tag,a_tag;
    wire [DATA_W-1:0] g_payload;
    wire [3:0] g_blocked;
    wire [LANES*DESC_W-1:0] used_lane_descriptors;
    wire [LANES*BYTE_W-1:0] used_lane_bytes;
    wire [SLOTS-1:0] active_slots;
    wire [SLOTS-1:0] bookable_slots,exhausted_slots;
    wire [DESC_W-1:0] effective_port_descriptors;
    wire [BYTE_W-1:0] effective_port_bytes;
    wire [LANES*DESC_W-1:0] effective_lane_descriptors;
    wire [LANES*BYTE_W-1:0] effective_lane_bytes;

    logic cp_valid=0,image_ready=0,done_ready=0;
    wire cp_ready,image_valid,done_valid,checkpoint_paused,image_last;
    logic [ID_W-1:0] cp_id;
    wire [ID_W-1:0] image_id,done_id;
    wire [SLOT_W-1:0] image_slot;
    wire [ROW_W-1:0] image_row;
    wire [DESC_W-1:0] done_native_d;
    wire [BYTE_W-1:0] done_native_b;
    wire [SUM_D_W-1:0] done_sum_d;
    wire [SUM_B_W-1:0] done_sum_b;
    wire [2:0] done_status;
    wire [SLOTS-1:0] done_live,done_bad_rows;
    wire [LANES-1:0] done_bad_lanes;
    wire [1:0] done_bad_port;
    wire [31:0] done_crc32;

    vector_credit_checkpoint_gate #(.LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(DATA_W),.ID_W(ID_W),.DRAIN_MAX(DRAIN_MAX),
        .PORT_DESCRIPTORS(4'd8),.PORT_BYTES(8'd30),.LANE_DESCRIPTORS({LANES{4'd5}}),
        .LANE_BYTES({LANES{8'd22}})) dut (.*);
    `include "vector_checkpoint_check.svh"

    wire [GRANT_W-1:0] grant_word={g_status,g_slot,g_lane,g_run,g_generation,g_descriptors,g_bytes,g_tag,g_payload,g_blocked};
    wire [ACK_W-1:0] ack_word={a_status,a_slot,a_run,a_generation,a_tag,a_released_descriptors,a_released_bytes,a_closed};
    wire [ID_W+SLOT_W+ROW_W:0] image_word={image_id,image_slot,image_row,image_last};
    logic grant_held=0,ack_held=0,row_held=0;
    logic [GRANT_W-1:0] stored_grant;
    logic [ACK_W-1:0] stored_ack;
    logic [ID_W+SLOT_W+ROW_W:0] stored_image;
    always @(posedge clk) begin
        if(!rst) begin
            if(checkpoint_paused && (s_ready || r_ready))
                $fatal(1,"native ingress leaked through checkpoint pause");
            if((grant_held && (!g_valid || grant_word!==stored_grant)) ||
               (ack_held && (!a_valid || ack_word!==stored_ack)) ||
               (row_held && (!image_valid || image_word!==stored_image)))
                $fatal(1,"checkpoint disturbed tx, return, or image offer under backpressure");
            {grant_held,ack_held,row_held}={g_valid&&!g_ready,a_valid&&!a_ready,image_valid&&!image_ready};
            {stored_grant,stored_ack,stored_image}={grant_word,ack_word,image_word};
        end
    end

    task automatic booking(input integer slot,lane,run,descriptors,bytes,tag);
        @(negedge clk);
        {s_valid,s_slot,s_lane,s_run,s_descriptors,s_bytes,s_tag,s_payload}=
            {1'b1,SLOT_W'(slot),LANE_W'(lane),RUN_W'(run),DESC_W'(descriptors),BYTE_W'(bytes),16'(tag),DATA_W'(tag+32)};
        do @(posedge clk); while(!s_ready);
        @(negedge clk);
        s_valid=0;
    endtask

    task automatic take_grant(input integer slot,lane,run,generation,descriptors,bytes,tag);
        while(!g_valid) @(negedge clk);
        if(grant_word!=={3'b0,SLOT_W'(slot),LANE_W'(lane),RUN_W'(run),GEN_W'(generation),
                         DESC_W'(descriptors),BYTE_W'(bytes),16'(tag),DATA_W'(tag+32),4'b0})
            $fatal(1,"native booked grant mismatch");
        g_ready=1;
        @(negedge clk);
        g_ready=0;
    endtask

    task automatic update(input integer slot,run,generation,mask,descriptors,bytes,tag);
        @(negedge clk);
        {r_valid,r_slot,r_run,r_generation,r_mask,r_descriptor_total,r_byte_total,r_tag}=
            {1'b1,SLOT_W'(slot),RUN_W'(run),GEN_W'(generation),2'(mask),DESC_W'(descriptors),BYTE_W'(bytes),16'(tag)};
        do @(posedge clk); while(!r_ready);
        @(negedge clk);
        r_valid=0;
    endtask

    task automatic take_ack(input integer slot,run,generation,tag,freed_d,freed_b,input logic closed);
        while(!a_valid) @(negedge clk);
        if(ack_word!=={3'b0,SLOT_W'(slot),RUN_W'(run),GEN_W'(generation),16'(tag),DESC_W'(freed_d),BYTE_W'(freed_b),closed})
            $fatal(1,"native return acknowledgment mismatch");
        a_ready=1;
        @(negedge clk);
        a_ready=0;
    endtask

    integer fixture;
    task automatic capture(input integer id,input logic has_rows);
        logic [ROW_W-1:0] expected_row;
        logic [RECEIPT_W-1:0] expected_done;
        if(has_rows)
            for(integer slot=0;slot<SLOTS;slot++) begin
                if($fscanf(fixture,"%h",expected_row)!=1) $fatal(1,"truncated native checkpoint tape");
                take_row(id,slot,2,expected_row);
            end
        if($fscanf(fixture,"%h",expected_done)!=1) $fatal(1,"truncated native checkpoint receipt");
        take_receipt(expected_done,3);
    endtask

    string tape,wave;
    integer trailing;
    initial begin
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing native checkpoint fixture");
        fixture=$fopen(tape,"r");
        if(!fixture) $fatal(1,"cannot open native checkpoint fixture");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_vector_checkpoint);
        end
        repeat(3) @(negedge clk);
        rst=0;
        booking(0,0,3,3,10,101);
        arm(1,1);
        repeat(2) @(negedge clk);
        if(!g_valid || !checkpoint_paused || image_valid)
            $fatal(1,"checkpoint captured an unpublished grant");
        take_grant(0,0,3,1,3,10,101);
        while(!image_valid) @(negedge clk);
        if(checkpoint_paused) $fatal(1,"native queue stayed paused while image awaited recorder");
        update(0,3,1,1,2,0,201);
        take_ack(0,3,1,201,2,0,0);
        booking(1,1,3,2,8,102);
        take_grant(1,1,3,1,2,8,102);
        capture(1,1);

        arm(2,1);
        capture(2,1);
        fork
            update(0,3,1,3,3,10,202);
            booking(0,1,4,1,4,103);
        join
        take_grant(0,1,4,2,1,4,103);
        take_ack(0,3,1,202,1,10,1);
        update(1,3,1,2,0,8,203);
        arm(3,1);
        capture(3,0);
        if(!a_valid) $fatal(1,"timeout silently dropped held native return receipt");
        take_ack(1,3,1,203,0,8,0);

        arm(4,1);
        capture(4,1);
        arm(4,0);
        capture(4,0);
        update(0,4,2,3,1,4,204);
        take_ack(0,4,2,204,1,4,1);
        update(1,3,1,3,2,8,205);
        take_ack(1,3,1,205,2,0,1);
        arm(5,1);
        capture(5,1);
        if($fscanf(fixture,"%h",trailing)==1 || checked_rows!=16 || checked_receipts!=6 ||
           used_port_descriptors!=0 || used_port_bytes!=0 || active_slots!=0)
            $fatal(1,"native checkpoint fixture did not retire all ownership");
        $fclose(fixture);
        $display("PASS native vector checkpoint drains grants, preserves rebinding and verifies partial returns");
        $finish;
    end
    initial begin
        #20000;
        $fatal(1,"native vector checkpoint watchdog");
    end
endmodule

`default_nettype wire
