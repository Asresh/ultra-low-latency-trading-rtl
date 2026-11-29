`timescale 1ns/1ps
`default_nettype none

// Pass shared-pool output through the original store-and-forward interface.
module tb_channel_pool_link;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [1:0] s_valid=0,s_first=0,s_last=0,abort_valid=0;
    logic [63:0] s_data=0;
    logic [7:0] s_keep=0;
    logic [31:0] s_tag=0;
    wire [1:0] s_ready,abort_ready,first_report_valid;
    wire [31:0] first_report_tag,first_report_bytes;
    wire [5:0] first_report_status;
    wire m_valid,m_ready,m_last,m_first;
    wire [23:0] m_data;
    wire [2:0] m_keep;
    wire [1:0] m_flow;
    wire [15:0] m_tag;
    channel_packet_pool #(.FLOWS(2),.SLOTS(3),.IN_BYTES(4),.OUT_BYTES(3),.MAX_FRAME(24)) pool (
        .clk,.rst,.s_valid,.s_ready,.s_data,.s_keep,.s_first,.s_last,.s_tag,.abort_valid,.abort_ready,
        .m_valid,.m_ready,.m_data,.m_keep,.m_first,.m_last,.m_flow,.m_tag,
        .report_valid(first_report_valid),.report_ready(2'b11),.report_tag(first_report_tag),
        .report_bytes(first_report_bytes),.report_status(first_report_status),.cfg_valid(1'b0),
        .cfg_ready(),.cfg_flow(2'b0),.cfg_guarantee(2'b0),.cfg_limit(2'b0),.cfg_result_valid(),
        .cfg_result_ready(1'b1),.cfg_status(),.cfg_result_flow(),.cfg_result_guarantee(),
        .cfg_result_limit(),.flow_occupied(),.free_slots()
    );

    logic sink_ready=0;
    wire sink_valid,sink_last,final_report_valid;
    wire [39:0] sink_data;
    wire [4:0] sink_keep;
    wire [15:0] sink_tag,final_report_bytes,final_report_tag;
    wire [2:0] final_report_status;
    packet_gearbox #(.IN_BYTES(3),.OUT_BYTES(5),.MAX_FRAME(24)) original (
        .clk,.rst,.s_valid(m_valid),.s_ready(m_ready),.s_data(m_data),.s_keep(m_keep),
        .s_last(m_last),.s_tag(m_tag),.m_valid(sink_valid),.m_ready(sink_ready),
        .m_data(sink_data),.m_keep(sink_keep),.m_last(sink_last),.m_tag(sink_tag),
        .report_valid(final_report_valid),.report_ready(1'b1),.report_tag(final_report_tag),
        .report_bytes(final_report_bytes),.report_status(final_report_status),.accepted_packets(),
        .rejected_packets(),.emitted_packets(),.emitted_bytes()
    );

    integer output_beats=0,forwarded=0,rejected=0;
    always @(posedge clk) if(!rst) begin
        if(sink_valid && sink_ready) begin
            case(output_beats)
                0: if({sink_tag,sink_last,sink_keep,sink_data}!=={16'h22,1'b1,5'h1,40'hb2})
                    $fatal(1,"other flow did not pass before first flow completed");
                1: if({sink_tag,sink_last,sink_keep,sink_data}!=={16'h11,1'b0,5'h1f,40'h5544332211})
                    $fatal(1,"first bytes changed between the two gearboxes");
                2: if({sink_tag,sink_last,sink_keep,sink_data}!=={16'h11,1'b1,5'h3,40'h7766})
                    $fatal(1,"final bytes changed between the two gearboxes");
                default: $fatal(1,"unexpected frame reached native sink");
            endcase
            output_beats++;
        end
        if(final_report_valid) begin
            if(final_report_status!=0 ||
               (forwarded==0 ? {final_report_tag,final_report_bytes}!=={16'h22,16'd1} :
                               {final_report_tag,final_report_bytes}!=={16'h11,16'd7}))
                $fatal(1,"native report differs from surviving pool frames");
            forwarded++;
        end
        for(integer flow=0;flow<2;flow=flow+1)
            if(first_report_valid[flow] && first_report_status[3*flow+:3]!=0) begin
                if((flow==0 && {first_report_status[0+:3],first_report_tag[0+:16],first_report_bytes[0+:16]}
                    !=={3'd5,16'h44,16'd4}) ||
                   (flow==1 && {first_report_status[3+:3],first_report_tag[16+:16],first_report_bytes[16+:16]}
                    !=={3'd2,16'h33,16'd5}))
                    $fatal(1,"incorrect local malformed or abort report");
                rejected++;
            end
        if(m_valid && m_ready && m_first &&
           ({m_flow,m_tag}!={2'd1,16'h22} && {m_flow,m_tag}!={2'd0,16'h11}))
            $fatal(1,"wrong flow identity passed to native converter");
    end

    task automatic beat(input integer flow,input logic [31:0] data,
                        input logic [3:0] keep,input logic first,last,input logic [15:0] tag);
        @(negedge clk);
        {s_valid[flow],s_data[32*flow+:32],s_keep[4*flow+:4],s_first[flow],s_last[flow],s_tag[16*flow+:16]}
            ={1'b1,data,keep,first,last,tag};
        do @(posedge clk); while(!s_ready[flow]);
        @(negedge clk);
        s_valid[flow]=0;
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        beat(0,32'h44332211,4'hf,1,0,16'h11);
        beat(1,32'hffffffb2,4'h1,1,1,16'h22);
        beat(0,32'hff776655,4'h7,0,1,16'h11);
        beat(1,32'h44332211,4'hf,1,0,16'h33);
        beat(1,32'haa,4'h1,0,1,16'h99);
        beat(0,32'h44332211,4'hf,1,0,16'h44);
        abort_valid=2'b01;
        @(posedge clk);
        if(!abort_ready[0]) $fatal(1,"capture did not accept abort");
        @(negedge clk);
        abort_valid=0;
        sink_ready=1;
        repeat(18) @(negedge clk);
        if(output_beats!=3 || forwarded!=2 || rejected!=2)
            $fatal(1,"native cascade did not conserve complete frames");
        $display("PASS native pool cascade: two complete frames, two isolated local faults");
        $finish;
    end

    initial begin #6000; $fatal(1,"native pool cascade timed out"); end
endmodule

`default_nettype wire
