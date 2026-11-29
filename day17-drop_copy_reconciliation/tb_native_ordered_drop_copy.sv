`timescale 1ns/1ps
`default_nettype none

module tb_native_ordered_drop_copy;
    localparam integer GW=4, SW=8, NS_W=2, R_W=4+NS_W+GW+2*SW+326;
    localparam logic [73:0] FILL={16'd0,8'h35,16'd7,32'd9,2'd0};
    localparam logic [73:0] BUST={16'd0,8'h35,16'd7,32'd9,2'd1};
    localparam logic [88:0] PAYLOAD={32'd444,24'd4,32'd7,1'b0};
    localparam logic [88:0] CORRUPT={32'd444,24'd5,32'd7,1'b0};
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic [1:0] s_valid=0;
    wire [1:0] s_ready,report_valid;
    logic [2*NS_W-1:0] s_namespaces=0;
    logic [2*GW-1:0] s_generations=0;
    logic [2*SW-1:0] s_sequences=0;
    logic [147:0] s_keys=0;
    logic [177:0] s_payloads=0;
    wire [2*R_W-1:0] report_words;
    wire [3:0] primary_ingress_status=report_words[R_W-1-:4];
    wire [3:0] copy_ingress_status=report_words[2*R_W-1-:4];

    logic c_valid=0;
    wire c_ready,ctl_valid;
    logic [NS_W-1:0] c_namespace=0;
    logic c_source=0;
    logic [GW-1:0] c_expected_generation=0,c_new_generation=0;
    logic [SW-1:0] c_start=0;
    wire [2:0] ctl_status;
    wire [3:0] quarantined,replay_required;
    wire [4*SW-1:0] committed_next,socket_next,required_start;
    wire m_valid,m_ready;
    wire [NS_W-1:0] m_namespace;
    wire [3:0] m_status,m_diff;
    wire [1:0] m_source;
    wire [73:0] m_key;
    wire [88:0] m_expected,m_observed;
    drop_copy_ordered_partitions #(
        .NAMESPACES(2),.DEPTH(3),.GENERATION_W(GW),.SEQUENCE_W(SW),
        .SETS(2),.WAIT_CYCLES(96),.HISTORY_CYCLES(96)
    ) dut (
        .clk,.rst,.s_valid,.s_ready,.s_namespaces,.s_generations,.s_sequences,.s_keys,.s_payloads,
        .report_valid,.report_ready(2'b11),.report_words,
        .c_valid,.c_ready,.c_namespace,.c_source,.c_expected_generation,.c_new_generation,.c_start,.c_tag(16'd0),
        .ctl_valid,.ctl_ready(1'b1),.ctl_status,.ctl_namespace(),.ctl_source(),.ctl_tag(),.ctl_generation(),
        .ctl_next(),.ctl_earliest(),.quarantined,.replay_required,.generations(),.committed_next,.socket_next,.required_start,
        .s_epoch_valid(1'b0),.s_epoch_ready(),.s_epoch_namespace(2'b0),.s_new_epoch(16'b0),
        .m_valid,.m_ready,.m_namespace,.m_status,.m_source,.m_key,.m_expected,.m_observed,.m_diff,
        .m_age(),.m_flushed(),.bad_namespace_count(),.active_epochs(),.pending_counts(),.namespace_metrics(),
        .namespace_incidents()
    );

    wire settlement_valid;
    wire [3:0] settlement_status;
    wire [NS_W-1:0] settlement_ns;
    wire signed [28:0] settlement_position;
    wire signed [60:0] settlement_cash;
    drop_copy_settlement #(.NAMESPACES(2),.SLOTS(8)) settlement (
        .clk,.rst,.s_valid(m_valid),.s_ready(m_ready),.s_namespace(m_namespace),.s_status(m_status),
        .s_source(m_source),.s_key(m_key),.s_expected(m_expected),.s_observed(m_observed),.s_diff(m_diff),
        .m_valid(settlement_valid),.m_ready(1'b1),.m_outcome(settlement_status),.m_namespace(settlement_ns),
        .m_key(),.m_epoch(),.m_state(),.m_position(settlement_position),.m_cash(settlement_cash),.m_open(),
        .position(),.cash(),.open_count(),.active_epochs(),.occupied_count()
    );

    integer settlement_count=0,native_count=0;
    always @(posedge clk) if(!rst) begin
        if(m_valid && m_ready) begin
            if(m_status>1 || m_expected==CORRUPT || m_observed==CORRUPT)
                $fatal(1,"fenced/replayed evidence reached a native diagnostic");
            native_count++;
        end
        if(settlement_valid) begin
            case(settlement_count)
                0: if({settlement_status,settlement_ns,settlement_position,settlement_cash}!=={4'd0,2'd0,29'd4,61'd28})
                    $fatal(1,"first fill did not book the expected position");
                1: if({settlement_status,settlement_ns,settlement_position,settlement_cash}!=={4'd0,2'd1,29'd4,61'd28})
                    $fatal(1,"healthy namespace could not book during conflict");
                2: if({settlement_status,settlement_ns,settlement_position,settlement_cash}!=={4'd1,2'd0,29'd0,61'd0})
                    $fatal(1,"first valid bust did not reverse the original exposure");
                default: $fatal(1,"unexpected additional settlement mutation");
            endcase
            settlement_count++;
        end
    end

    task automatic configure(input integer ns,lane,old_gen,new_gen,first_sequence,status);
        @(negedge clk);
        {c_valid,c_namespace,c_source,c_expected_generation,c_new_generation,c_start}=
            {1'b1,NS_W'(ns),1'(lane),GW'(old_gen),GW'(new_gen),SW'(first_sequence)};
        do @(posedge clk); while(!c_ready);
        @(negedge clk);
        c_valid=0;
        if(!ctl_valid || ctl_status!=3'(status))
            $fatal(1,"unexpected reconnect receipt %0d (expected %0d)",ctl_status,status);
    endtask

    task automatic event_beat(input integer ns,lane,gen,seq,status,
                              input logic [73:0] key,input logic [88:0] payload);
        @(negedge clk);
        {s_valid[lane],s_namespaces[lane*NS_W+:NS_W],s_generations[lane*GW+:GW],
         s_sequences[lane*SW+:SW],s_keys[lane*74+:74],s_payloads[lane*89+:89]}=
            {1'b1,NS_W'(ns),GW'(gen),SW'(seq),key,payload};
        do @(posedge clk); while(!s_ready[lane]);
        @(negedge clk);
        s_valid[lane]=0;
        while(!report_valid[lane]) @(negedge clk);
        if(report_words[lane*R_W+R_W-1-:4]!=4'(status))
            $fatal(1,"unexpected ingress outcome lane=%0d seq=%0d status=%0d",lane,seq,status);
        if(status==3 && report_words[lane*R_W+163+:163]!=={FILL,PAYLOAD})
            $fatal(1,"conflict receipt did not preserve the exact historical evidence");
    endtask

    string wave;
    initial begin
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_ordered_drop_copy);
        end
        repeat(3) @(negedge clk);
        rst=0;
        configure(0,0,0,1,10,0);
        configure(0,1,0,1,30,0);
        configure(1,0,0,1,50,0);
        configure(1,1,0,1,70,0);
        event_beat(0,0,1,10,0,FILL,PAYLOAD);
        event_beat(0,1,1,30,0,FILL,PAYLOAD);
        wait(settlement_count==1);
        event_beat(0,0,1,10,2,FILL,PAYLOAD);
        event_beat(0,0,1,10,3,FILL,CORRUPT);
        event_beat(0,0,1,11,7,BUST,PAYLOAD);
        configure(0,0,1,2,11,5);
        event_beat(1,0,1,50,0,FILL,PAYLOAD);
        event_beat(1,1,1,70,0,FILL,PAYLOAD);
        wait(settlement_count==2);
        configure(0,0,1,2,10,0);
        event_beat(0,0,1,10,6,FILL,PAYLOAD);
        event_beat(0,0,2,10,1,FILL,PAYLOAD);
        event_beat(0,1,1,31,0,BUST,PAYLOAD);
        event_beat(0,0,2,11,0,BUST,PAYLOAD);
        wait(settlement_count==3);
        repeat(7) @(negedge clk);
        if(quarantined!=0 || replay_required!=0 || native_count!=6 || committed_next[0+:SW]!=12)
            $fatal(1,"native ordered evidence did not apply six unique observations");
        $display("PASS native partitions and settlement through ordinal conflict and exact overlap");
        $finish;
    end

    initial begin #12000; $fatal(1,"native ordered drop-copy fixture timed out"); end
endmodule

`default_nettype wire
