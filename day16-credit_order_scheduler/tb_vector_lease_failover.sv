`timescale 1ns/1ps
`default_nettype none

module tb_vector_lease_failover #(
    parameter integer LANES=3, PATHS=2, DEPTH=3, SLOTS=5, EPOCH_W=4
);
    localparam integer DESC_W=4, BYTE_W=8, GEN_W=5, RUN_W=5, DATA_W=24;
    localparam integer LANE_W=$clog2(LANES+1), PATH_W=$clog2(PATHS+1), SLOT_W=$clog2(SLOTS+1);
    localparam integer ORDER_W=DESC_W+BYTE_W+16+DATA_W;
    localparam integer TX_W=1+SLOT_W+LANE_W+RUN_W+GEN_W+EPOCH_W+ORDER_W;
    localparam integer CMD_W=LANE_W+RUN_W+EPOCH_W+1+PATH_W, CFG_W=CMD_W+4;
    localparam integer RET_W=PATH_W+EPOCH_W+SLOT_W+RUN_W+GEN_W+2+DESC_W+BYTE_W+16;
    localparam integer ACK_W=RET_W+3;

    function automatic logic [LANES*BYTE_W-1:0] quanta();
        for(integer lane=0;lane<LANES;lane=lane+1)
            case(lane%4)
                0: quanta[lane*BYTE_W+:BYTE_W]=8'd5;
                1: quanta[lane*BYTE_W+:BYTE_W]=8'd10;
                2: quanta[lane*BYTE_W+:BYTE_W]=8'd7;
                3: quanta[lane*BYTE_W+:BYTE_W]=8'd3;
            endcase
    endfunction

    function automatic logic [LANES*PATH_W-1:0] reset_paths();
        for(integer lane=0;lane<LANES;lane=lane+1)
            reset_paths[lane*PATH_W+:PATH_W]=PATH_W'(lane%PATHS);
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
    for(genvar lane=0;lane<LANES;lane=lane+1) begin : input_lanes
        assign {s_descriptors[lane*DESC_W+:DESC_W],s_bytes[lane*BYTE_W+:BYTE_W],
                s_tags[lane*16+:16],s_payloads[lane*DATA_W+:DATA_W]}=order_word[lane*ORDER_W+:ORDER_W];
    end

    wire g_valid,g_ready;
    wire [2:0] g_status;
    wire [SLOT_W-1:0] g_slot;
    wire [LANE_W-1:0] g_lane;
    wire [RUN_W-1:0] g_run;
    wire [GEN_W-1:0] g_generation;
    wire [DESC_W-1:0] g_descriptors;
    wire [BYTE_W-1:0] g_bytes;
    wire [15:0] g_tag;
    wire [DATA_W-1:0] g_payload;

    logic c_valid=0,cfg_ready=0;
    wire c_ready,cfg_valid,cfg_enabled;
    wire [2:0] cfg_status;
    wire [LANE_W-1:0] c_lane,cfg_lane;
    wire [RUN_W-1:0] c_run,cfg_run;
    wire [EPOCH_W-1:0] c_expected_epoch,cfg_epoch;
    wire c_enable;
    wire [PATH_W-1:0] c_path,cfg_path;
    logic [CMD_W-1:0] command_word='0;
    assign {c_lane,c_run,c_expected_epoch,c_enable,c_path}=command_word;
    wire [CFG_W-1:0] cfg_word=cfg_valid ? {cfg_valid,cfg_status,cfg_lane,cfg_run,cfg_epoch,cfg_enabled,cfg_path} : '0;

    logic [PATHS-1:0] m_ready='0;
    wire [PATHS-1:0] m_valid;
    wire [PATHS*SLOT_W-1:0] m_slots;
    wire [PATHS*LANE_W-1:0] m_lanes;
    wire [PATHS*RUN_W-1:0] m_runs;
    wire [PATHS*GEN_W-1:0] m_generations;
    wire [PATHS*EPOCH_W-1:0] m_epochs;
    wire [PATHS*DESC_W-1:0] m_descriptors;
    wire [PATHS*BYTE_W-1:0] m_bytes;
    wire [PATHS*16-1:0] m_tags;
    wire [PATHS*DATA_W-1:0] m_payloads;
    wire [PATHS*TX_W-1:0] tx_word;
    for(genvar path=0;path<PATHS;path=path+1) begin : transmit_paths
        assign tx_word[path*TX_W+:TX_W]={m_valid[path],m_slots[path*SLOT_W+:SLOT_W],m_lanes[path*LANE_W+:LANE_W],
            m_runs[path*RUN_W+:RUN_W],m_generations[path*GEN_W+:GEN_W],m_epochs[path*EPOCH_W+:EPOCH_W],
            m_descriptors[path*DESC_W+:DESC_W],m_bytes[path*BYTE_W+:BYTE_W],
            m_tags[path*16+:16],m_payloads[path*DATA_W+:DATA_W]};
    end

    logic r_valid=0,a_ready=0;
    wire r_ready,a_valid,a_closed;
    wire [2:0] a_status,na_status;
    wire [PATH_W-1:0] r_path,a_path;
    wire [EPOCH_W-1:0] r_epoch,a_epoch;
    wire [SLOT_W-1:0] r_slot,a_slot,nr_slot,na_slot;
    wire [RUN_W-1:0] r_run,a_run,nr_run,na_run;
    wire [GEN_W-1:0] r_generation,a_generation,nr_generation,na_generation;
    wire [1:0] r_mask,nr_mask;
    wire [DESC_W-1:0] r_descriptor_total,nr_descriptor_total,a_released_descriptors,na_released_descriptors,used_d;
    wire [BYTE_W-1:0] r_byte_total,nr_byte_total,a_released_bytes,na_released_bytes,used_b;
    wire [15:0] r_tag,a_tag,nr_tag,na_tag;
    wire nr_valid,nr_ready,na_valid,na_ready,na_closed;
    logic [RET_W-1:0] return_word='0;
    assign {r_path,r_epoch,r_slot,r_run,r_generation,r_mask,r_descriptor_total,r_byte_total,r_tag}=return_word;
    wire [ACK_W-1:0] ack_word=a_valid ? {a_valid,a_status,a_path,a_epoch,a_slot,a_run,a_generation,a_tag,
        a_released_descriptors,a_released_bytes,a_closed} : '0;

    wire [LANES*SLOT_W-1:0] queued_counts;
    wire [LANES*EPOCH_W-1:0] route_epochs;
    wire [LANES*PATH_W-1:0] route_paths;
    wire [LANES-1:0] route_enabled;
    wire [SLOTS-1:0] occupied_slots,published_slots,native_slots;
    wire [PATHS-1:0] held_paths;
    vector_lease_failover #(
        .LANES(LANES),.PATHS(PATHS),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(DATA_W),.EPOCH_W(EPOCH_W),.RESET_PATHS(reset_paths())
    ) dut (.*);

    vector_credit_scheduler #(
        .LANES(LANES),.DEPTH(DEPTH),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(DATA_W),.DESCRIPTOR_WORK(3),
        .PORT_DESCRIPTORS(4'd9),.PORT_BYTES(8'd23),.LANE_DESCRIPTORS({LANES{4'd5}}),
        .LANE_BYTES({LANES{8'd18}}),.QUANTA(quanta())
    ) native (
        .g_blocked(),.r_valid(nr_valid),.r_ready(nr_ready),.r_slot(nr_slot),.r_run(nr_run),
        .r_generation(nr_generation),.r_mask(nr_mask),.r_descriptor_total(nr_descriptor_total),
        .r_byte_total(nr_byte_total),.r_tag(nr_tag),
        .a_valid(na_valid),.a_ready(na_ready),.a_status(na_status),.a_slot(na_slot),
        .a_run(na_run),.a_generation(na_generation),.a_tag(na_tag),
        .a_released_descriptors(na_released_descriptors),.a_released_bytes(na_released_bytes),.a_closed(na_closed),
        .used_port_descriptors(used_d),.used_port_bytes(used_b),.used_lane_descriptors(),.used_lane_bytes(),
        .active_slots(native_slots),.exhausted_slots(),.queue_depth(),.credit_eligible(),.lane_deficits(),.advances(),.*
    );

    logic [LANES-1:0] expect_s,expect_rejected,expect_enabled;
    logic expect_c,expect_r;
    logic [CFG_W-1:0] expect_cfg;
    logic [PATHS*TX_W-1:0] expect_tx,last_tx;
    logic [ACK_W-1:0] expect_ack;
    logic [DESC_W-1:0] expect_d;
    logic [BYTE_W-1:0] expect_b;
    logic [SLOTS-1:0] expect_native,expect_occupied,expect_published;
    logic [LANES*SLOT_W-1:0] expect_queued;
    logic [LANES*EPOCH_W-1:0] expect_epochs;
    logic [LANES*PATH_W-1:0] expect_paths;
    logic [PATHS-1:0] expect_held,was_stalled='0;
    string tape,wave;
    integer cycles=0,sent=0,closed=0,wrong_route=0,old_path_sent=0,changes=0;
    logic [GEN_W-1:0] last_sent_generation [0:SLOTS-1];

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing failover tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_vector_lease_failover);
        end
        fd=$fopen(tape,"r");
        if(!fd)
            $fatal(1,"could not open failover tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,run_identity,s_valid,order_word,c_valid,command_word,cfg_ready,m_ready,r_valid,return_word,a_ready,
                expect_s,expect_rejected,expect_c,expect_cfg,expect_tx,expect_r,expect_ack,
                expect_d,expect_b,expect_native,expect_queued,expect_epochs,expect_paths,expect_enabled,
                expect_occupied,expect_published,expect_held);
            if(fields==28) begin
                #1;
                if(rst)
                    for(integer slot=0;slot<SLOTS;slot=slot+1)
                        last_sent_generation[slot]='0;
                if({s_ready,s_rejected,c_ready,cfg_word,r_ready,ack_word} !==
                   {expect_s,expect_rejected,expect_c,expect_cfg,expect_r,expect_ack})
                    $fatal(1,"cycle %0d command/ack mismatch: s=%h/%h cfg=%h/%h rc=%b/%b ack=%h/%h",
                        cycles,s_ready,expect_s,cfg_word,expect_cfg,r_ready,expect_r,ack_word,expect_ack);
                if(tx_word!==expect_tx)
                    $fatal(1,"cycle %0d adapter offers differ: %h expected %h",cycles,tx_word,expect_tx);
                if(!rst && {used_d,used_b,native_slots,queued_counts,route_epochs,route_paths,route_enabled,
                            occupied_slots,published_slots,held_paths} !==
                           {expect_d,expect_b,expect_native,expect_queued,expect_epochs,expect_paths,expect_enabled,
                            expect_occupied,expect_published,expect_held})
                    $fatal(1,"cycle %0d route epoch, queue or ledger ownership differs",cycles);
                if(!rst)
                    for(integer path=0;path<PATHS;path=path+1) begin
                        if(was_stalled[path] && tx_word[path*TX_W+:TX_W]!==last_tx[path*TX_W+:TX_W])
                            $fatal(1,"migration changed a held adapter offer");
                        if(m_valid[path] && m_ready[path]) begin
                            if(m_generations[path*GEN_W+:GEN_W]<=last_sent_generation[m_slots[path*SLOT_W+:SLOT_W]])
                                $fatal(1,"same lease sent more than once");
                            last_sent_generation[m_slots[path*SLOT_W+:SLOT_W]]=m_generations[path*GEN_W+:GEN_W];
                            sent=sent+1;
                            if(held_paths[path] && m_epochs[path*EPOCH_W+:EPOCH_W]!=route_epochs[int'(m_lanes[path*LANE_W+:LANE_W])*EPOCH_W+:EPOCH_W])
                                old_path_sent=old_path_sent+1;
                        end
                    end
                was_stalled=m_valid & ~m_ready;
                last_tx=tx_word;
                changes=changes+int'(cfg_valid && cfg_ready && cfg_status==0);
                closed=closed+int'(a_valid && a_ready && a_closed);
                wrong_route=wrong_route+int'(a_valid && a_ready && a_status==6);
                cycles=cycles+1;
                @(negedge clk);
            end
        end while(fields==28);
        if(fields!=-1 || cycles<65 || sent<4 || closed<4 || wrong_route<1 || !old_path_sent || changes<3)
            $fatal(1,"missing route evacuation coverage");
        $display("PASS vector lease failover %0d lanes/%0d paths %0d cycles, %0d sends, %0d closes, %0d old-path sends, %0d wrong-route returns",
                 LANES,PATHS,cycles,sent,closed,old_path_sent,wrong_route);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"failover comparison timed out");
    end
endmodule

`default_nettype wire
