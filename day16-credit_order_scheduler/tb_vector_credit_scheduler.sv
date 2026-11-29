`timescale 1ns/1ps
`default_nettype none

module tb_vector_credit_scheduler #(
    parameter integer LANES=3,
    parameter integer DEPTH=3,
    parameter integer SLOTS=4
);
    localparam integer DESC_W=4,BYTE_W=8,GEN_W=5,RUN_W=5,DATA_W=24;
    localparam integer LANE_W=$clog2(LANES+1),SLOT_W=$clog2(SLOTS+1),COUNT_W=$clog2(DEPTH+1);
    localparam integer ORDER_W=DESC_W+BYTE_W+16+DATA_W,BALANCE_W=10;
    localparam integer RETURN_W=SLOT_W+RUN_W+GEN_W+2+DESC_W+BYTE_W+16;
    localparam integer GRANT_W=ORDER_W+3+SLOT_W+LANE_W+RUN_W+GEN_W+4;
    localparam integer ACK_W=RETURN_W+2;

    function automatic logic [LANES*BYTE_W-1:0] quanta();
        for(integer lane=0;lane<LANES;lane=lane+1) begin
            case(lane%4)
                0: quanta[lane*BYTE_W+:BYTE_W]=8'd5;
                1: quanta[lane*BYTE_W+:BYTE_W]=8'd10;
                2: quanta[lane*BYTE_W+:BYTE_W]=8'd7;
                3: quanta[lane*BYTE_W+:BYTE_W]=8'd3;
            endcase
        end
    endfunction

    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [RUN_W-1:0] run_identity=0;
    logic [LANES-1:0] s_valid='0;
    wire [LANES-1:0] s_ready,s_rejected;
    wire [LANES*DESC_W-1:0] s_descriptors;
    wire [LANES*BYTE_W-1:0] s_bytes;
    wire [LANES*16-1:0] s_tags;
    wire [LANES*DATA_W-1:0] s_payloads;
    logic [LANES*ORDER_W-1:0] order_word='0;
    for(genvar lane=0;lane<LANES;lane=lane+1) begin : ingress
        assign {s_descriptors[lane*DESC_W+:DESC_W],s_bytes[lane*BYTE_W+:BYTE_W],
                s_tags[lane*16+:16],s_payloads[lane*DATA_W+:DATA_W]}=order_word[lane*ORDER_W+:ORDER_W];
    end
    logic g_ready=0,r_valid=0,a_ready=0;
    wire g_valid,r_ready,a_valid,a_closed;
    wire [2:0] g_status,a_status;
    logic [SLOT_W-1:0] r_slot;
    wire [SLOT_W-1:0] g_slot,a_slot;
    wire [LANE_W-1:0] g_lane;
    logic [RUN_W-1:0] r_run;
    wire [RUN_W-1:0] g_run,a_run;
    logic [GEN_W-1:0] r_generation;
    wire [GEN_W-1:0] g_generation,a_generation;
    logic [1:0] r_mask;
    logic [DESC_W-1:0] r_descriptor_total;
    logic [BYTE_W-1:0] r_byte_total;
    logic [15:0] r_tag;
    wire [DESC_W-1:0] g_descriptors,a_released_descriptors,used_port_descriptors;
    wire [BYTE_W-1:0] g_bytes,a_released_bytes,used_port_bytes;
    wire [15:0] g_tag,a_tag;
    wire [DATA_W-1:0] g_payload;
    wire [3:0] g_blocked;
    wire [LANES*DESC_W-1:0] used_lane_descriptors;
    wire [LANES*BYTE_W-1:0] used_lane_bytes;
    wire [SLOTS-1:0] active_slots,exhausted_slots;
    wire [LANES*COUNT_W-1:0] queue_depth;
    wire [LANES-1:0] credit_eligible;
    wire [LANES*BALANCE_W-1:0] lane_deficits;
    wire [BALANCE_W-1:0] advances;

    vector_credit_scheduler #(
        .LANES(LANES),.DEPTH(DEPTH),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(DATA_W),.DESCRIPTOR_WORK(3),
        .PORT_DESCRIPTORS(4'd9),.PORT_BYTES(8'd23),.LANE_DESCRIPTORS({LANES{4'd5}}),
        .LANE_BYTES({LANES{8'd18}}),.QUANTA(quanta())
    ) dut (.*);

    logic [RETURN_W-1:0] return_word,held_return;
    logic [LANES*ORDER_W-1:0] held_orders;
    logic [LANES-1:0] held_lanes='0;
    logic [LANES-1:0] expected_ready,expected_rejected,expected_eligible;
    logic expected_g,expected_r,expected_a;
    logic [GRANT_W-1:0] expected_grant,held_grant;
    logic [ACK_W-1:0] expected_ack,held_ack;
    logic [DESC_W-1:0] expected_port_d;
    logic [BYTE_W-1:0] expected_port_b;
    logic [LANES*DESC_W-1:0] expected_lane_d;
    logic [LANES*BYTE_W-1:0] expected_lane_b;
    logic [SLOTS-1:0] expected_active,expected_exhausted;
    logic [LANES*COUNT_W-1:0] expected_depth;
    logic [LANES*BALANCE_W-1:0] expected_deficits;
    logic [BALANCE_W-1:0] expected_advances;
    logic grant_stalled=0,ack_stalled=0,return_stalled=0;
    wire [GRANT_W-1:0] grant_word=g_valid ? {g_status,g_slot,g_lane,g_run,g_generation,
        g_descriptors,g_bytes,g_tag,g_payload,g_blocked} : '0;
    wire [ACK_W-1:0] ack_word=a_valid ? {a_status,a_slot,a_run,a_generation,a_tag,
        a_released_descriptors,a_released_bytes,a_closed} : '0;
    string tape,wave;
    integer cycles=0,bookings=0,returns=0,cross_lane_bypass=0;

    initial begin
        integer file,fields;
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing vector scheduler comparison tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_vector_credit_scheduler);
        end
        file=$fopen(tape,"r");
        if(!file)
            $fatal(1,"could not open vector scheduler trace");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,run_identity,s_valid,order_word,g_ready,r_valid,return_word,a_ready,
                expected_ready,expected_rejected,expected_g,expected_grant,expected_r,expected_a,
                expected_ack,expected_port_d,expected_port_b,expected_lane_d,expected_lane_b,
                expected_active,expected_exhausted,expected_depth,expected_eligible,expected_deficits,
                expected_advances);
            if(fields==25) begin
                {r_slot,r_run,r_generation,r_mask,r_descriptor_total,r_byte_total,r_tag}=return_word;
                #1;
                if({s_ready,s_rejected,credit_eligible,advances}!==
                   {expected_ready,expected_rejected,expected_eligible,expected_advances})
                    $fatal(1,"cycle %0d ingress %h/%h vs %h/%h, eligibility %h vs %h, rounds %h vs %h",
                           cycles,s_ready,s_rejected,expected_ready,expected_rejected,
                           credit_eligible,expected_eligible,advances,expected_advances);
                if({g_valid,grant_word,r_ready,a_valid,ack_word}!==
                   {expected_g,expected_grant,expected_r,expected_a,expected_ack})
                    $fatal(1,"cycle %0d grant %h vs %h, ack %h vs %h, valids/ready %b vs %b",
                           cycles,grant_word,expected_grant,ack_word,expected_ack,
                           {g_valid,r_ready,a_valid},{expected_g,expected_r,expected_a});
                if(!rst && {used_port_descriptors,used_port_bytes,used_lane_descriptors,used_lane_bytes,
                            active_slots,exhausted_slots,queue_depth,lane_deficits}!==
                           {expected_port_d,expected_port_b,expected_lane_d,expected_lane_b,
                            expected_active,expected_exhausted,expected_depth,expected_deficits})
                    $fatal(1,"cycle %0d ownership, FIFO depth, or deficit mismatch",cycles);
                if(!rst) begin
                    if((grant_stalled && (!g_valid || grant_word!==held_grant)) ||
                       (ack_stalled && (!a_valid || ack_word!==held_ack)))
                        $fatal(1,"cycle %0d held grant or return acknowledgment changed",cycles);
                    if(return_stalled && (!r_valid || return_word!==held_return))
                        $fatal(1,"cycle %0d test producer changed its held return",cycles);
                    for(integer lane=0;lane<LANES;lane=lane+1)
                        if(held_lanes[lane] && (!s_valid[lane] ||
                           order_word[lane*ORDER_W+:ORDER_W]!==held_orders[lane*ORDER_W+:ORDER_W]))
                            $fatal(1,"cycle %0d test producer changed its held ingress lane %0d",cycles,lane);
                    if(g_valid && (g_status!=0 || g_generation==0 || g_blocked!=0))
                        $fatal(1,"cycle %0d selected head could not acquire the advertised lease",cycles);
                end
                held_lanes=rst ? '0 : s_valid & ~s_ready;
                grant_stalled=!rst && g_valid && !g_ready;
                ack_stalled=!rst && a_valid && !a_ready;
                return_stalled=!rst && r_valid && !r_ready;
                held_orders=order_word;
                held_grant=grant_word;
                held_ack=ack_word;
                held_return=return_word;
                bookings=bookings+int'(g_valid && g_ready);
                returns=returns+int'(a_valid && a_ready);
                if(dut.issue && dut.selected_lane!=0 && queue_depth[0+:COUNT_W]!=0 && !credit_eligible[0])
                    cross_lane_bypass=cross_lane_bypass+1;
                cycles=cycles+1;
                @(negedge clk);
            end
        end while(fields==25);
        if(fields!=-1 || cycles<60 || bookings<3 || returns<3 || (LANES>1 && !cross_lane_bypass))
            $fatal(1,"missing credit scheduler coverage %0d %0d %0d %0d %0d",
                   fields,cycles,bookings,returns,cross_lane_bypass);
        $display("PASS vector scheduler %0d lanes/%0d FIFO/%0d slots, %0d cycles, %0d grants, %0d returns, %0d lane-zero bypasses",
                 LANES,DEPTH,SLOTS,cycles,bookings,returns,cross_lane_bypass);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"vector scheduler comparison timed out");
    end
endmodule

`default_nettype wire
