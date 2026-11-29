`timescale 1ns/1ps
`default_nettype none

module tb_vector_credit_gate #(
    parameter integer LANES=3,
    parameter integer SLOTS=7
);
    localparam integer DESC_W=4,BYTE_W=8,GEN_W=3,RUN_W=5,DATA_W=32;
    localparam integer LANE_W=$clog2(LANES+1),SLOT_W=$clog2(SLOTS+1);
    localparam integer REQUEST_W=1+SLOT_W+LANE_W+RUN_W+DESC_W+BYTE_W+16+DATA_W;
    localparam integer RETURN_W=1+SLOT_W+RUN_W+GEN_W+2+DESC_W+BYTE_W+16;
    localparam integer GRANT_W=REQUEST_W+3+GEN_W+4,ACK_W=RETURN_W+2;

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

    vector_credit_gate #(.LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(DATA_W),.PORT_DESCRIPTORS(4'd8),.PORT_BYTES(8'd30),
        .LANE_DESCRIPTORS({LANES{4'd5}}),.LANE_BYTES({LANES{8'd22}})) dut (.*);

    logic [REQUEST_W-1:0] request_word;
    logic [RETURN_W-1:0] return_word;
    logic expect_s_ready,expect_r_ready;
    logic [GRANT_W-1:0] expect_grant,held_grant;
    logic [ACK_W-1:0] expect_ack,held_ack;
    logic [DESC_W-1:0] expect_port_descriptors;
    logic [BYTE_W-1:0] expect_port_bytes;
    logic [LANES*DESC_W-1:0] expect_lane_descriptors;
    logic [LANES*BYTE_W-1:0] expect_lane_bytes;
    logic [SLOTS-1:0] expect_active;
    logic grant_stalled=0,ack_stalled=0;
    wire [GRANT_W-1:0] grant_word = g_valid ? {g_valid,g_status,g_slot,g_lane,g_run,g_generation,
        g_descriptors,g_bytes,g_tag,g_payload,g_blocked} : '0;
    wire [ACK_W-1:0] ack_word = a_valid ? {a_valid,a_status,a_slot,a_run,a_generation,a_tag,
        a_released_descriptors,a_released_bytes,a_closed} : '0;
    string tape,wave;
    integer cycles=0,bookings=0,returns=0;

    initial begin
        integer file,rc;
        if (!$value$plusargs("tape=%s",tape)) $fatal(1,"missing native credit comparison tape");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_vector_credit_gate);
        end
        file=$fopen(tape,"r");
        if (!file) $fatal(1,"could not read vector credit trace");
        repeat(3) @(negedge clk);
        do begin
            rc=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,g_ready,a_ready,request_word,return_word,expect_s_ready,expect_r_ready,
                expect_grant,expect_ack,expect_port_descriptors,expect_port_bytes,
                expect_lane_descriptors,expect_lane_bytes,expect_active);
            if (rc==14) begin
                {s_valid,s_slot,s_lane,s_run,s_descriptors,s_bytes,s_tag,s_payload}=request_word;
                {r_valid,r_slot,r_run,r_generation,r_mask,r_descriptor_total,r_byte_total,r_tag}=return_word;
                #1;
                if ({s_ready,r_ready}!=={expect_s_ready,expect_r_ready} ||
                    {grant_word,ack_word}!=={expect_grant,expect_ack})
                    $fatal(1,"cycle %0d grant %h vs %h or ack %h vs %h",
                           cycles,grant_word,expect_grant,ack_word,expect_ack);
                if (!rst && {used_port_descriptors,used_port_bytes,used_lane_descriptors,
                            used_lane_bytes,active_slots} !==
                            {expect_port_descriptors,expect_port_bytes,expect_lane_descriptors,
                             expect_lane_bytes,expect_active})
                    $fatal(1,"credit or ownership mismatch at cycle %0d",cycles);
                if (!rst && ((grant_stalled && grant_word!==held_grant) ||
                             (ack_stalled && ack_word!==held_ack)))
                    $fatal(1,"held return or grant changed");
                grant_stalled=g_valid && !g_ready;
                ack_stalled=a_valid && !a_ready;
                held_grant=grant_word;
                held_ack=ack_word;
                cycles=cycles+1;
                bookings=bookings+int'(g_valid && g_ready);
                returns=returns+int'(a_valid && a_ready);
                @(negedge clk);
            end
        end while(rc==14);
        if (rc!=-1 || cycles<1000 || !bookings || !returns)
            $fatal(1,"missing vector credit comparison coverage");
        $display("PASS vector credits %0d/%0d lanes/slots %0d cycles %0d grant receipts %0d returns",
                 LANES,SLOTS,cycles,bookings,returns);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"vector credit compare timed out");
    end
endmodule

`default_nettype wire
