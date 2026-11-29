`timescale 1ns/1ps
`default_nettype none

module tb_latency_operation_native;
    logic ref_clk=0,power_reset=0;
    logic [2:0] probe_clk=0;
    always #5 ref_clk=!ref_clk;
    always #3 probe_clk[0]=!probe_clk[0];
    always #7 probe_clk[1]=!probe_clk[1];
    always #11 probe_clk[2]=!probe_clk[2];
    logic [2:0] probe_valid=0,probe_end=0;
    logic [47:0] probe_tags=0;
    logic [5:0] probe_classes=0;
    wire [2:0] probe_ready;
    logic s_awvalid=0,s_wvalid=0,s_bready=0;
    logic [31:0] s_wdata=0;
    wire s_awready,s_wready,s_bvalid;
    wire [1:0] s_bresp;
    wire event_valid,epoch_exhausted;
    wire [319:0] event_data;
    wire [7:0] event_epoch;
    wire [63:0] now_tick;
    multiclock_latency_telemetry #(.PROBES(3),.FIFO_ADDRESS_W(2),.TABLE_INDEX_W(3),
        .HIST_BINS(12),.TRACE_ADDRESS_W(3)) native (
        .ref_clk,.power_reset,.pps_async(1'b0),.probe_clk,.probe_valid,.probe_ready,
        .probe_tags,.probe_classes,.probe_end,
        .s_awaddr(12'h008),.s_awvalid,.s_awready,.s_wdata,.s_wstrb(4'hf),.s_wvalid,.s_wready,
        .s_bresp,.s_bvalid,.s_bready,.s_araddr(12'b0),.s_arvalid(1'b0),.s_arready(),
        .s_rdata(),.s_rresp(),.s_rvalid(),.s_rready(1'b1),
        .event_valid,.event_ready(1'b1),.event_data,.event_epoch,
        .hist_valid(),.hist_ready(1'b1),.hist_word(),.hist_first(),.hist_last(),
        .trace_valid(),.trace_ready(1'b1),.trace_word(),.trace_first(),.trace_last(),
        .pps_valid(),.pps_ready(1'b1),.pps_ticks(),.pps_nanoseconds(),.now_tick,.now_ns(),.epoch_exhausted
    );
    wire m_valid,topology_valid,m_seams_present,m_peak_stage;
    logic m_ready=0;
    wire [2:0] m_status;
    wire [7:0] m_epoch;
    wire [15:0] m_tag;
    wire [1:0] m_present;
    wire [63:0] m_span,m_stage_sum,m_seam_sum,m_peak_ticks,m_seams;
    wire [127:0] m_starts,m_stops,m_stage_ticks;
    latency_operation_attribution #(.STAGES(2),.ROWS(4),.MAX_SEAM_TICKS(64'd128),
        .PATH_KEYS({24'h010102,24'h030001})) tap (
        .clk(ref_clk),.rst(native.core.ref_reset),.now_tick,.active(!epoch_exhausted),
        .active_epoch(event_epoch),.sample_valid(event_valid),.sample_epoch(event_epoch),.sample_data(event_data),
        .sample_status(),.topology_valid,.occupied_rows(),.sample_counts(),
        .m_valid,.m_ready,.m_status,.m_epoch,.m_tag,.m_present,.m_closed_tick(),
        .m_span,.m_stage_sum,.m_seam_sum,.m_peak_ticks,.m_peak_stage,.m_starts,.m_stops,
        .m_stage_ticks,.m_seams,.m_seams_present
    );

    logic [319:0] first_leg,second_leg;
    integer matched_count=0,fence_samples=0;
    always @(posedge ref_clk) if(event_valid && event_data[319:317]==1) begin
        if(event_data[308:293]==16'h91) begin
            if(event_data[316:309]==3) first_leg=event_data;
            if(event_data[316:309]==1) second_leg=event_data;
            matched_count++;
        end
        if(event_data[308:293]==16'h92) fence_samples++;
    end

    task automatic control(input logic [31:0] value);
        @(negedge ref_clk);
        s_wdata=value;
        fork
            begin
                s_awvalid=1;
                do @(posedge ref_clk); while(!s_awready);
                @(negedge ref_clk);
                s_awvalid=0;
            end
            begin
                s_wvalid=1;
                do @(posedge ref_clk); while(!s_wready);
                @(negedge ref_clk);
                s_wvalid=0;
            end
        join
        while(!s_bvalid) @(negedge ref_clk);
        if(s_bresp!=0) $fatal(1,"control write failed");
        s_bready=1;
        @(negedge ref_clk);
        s_bready=0;
    endtask

    task automatic probe(input integer lane,input logic [15:0] tag,
                         input logic [1:0] class_id,input logic ending);
        @(negedge probe_clk[lane]);
        {probe_valid[lane],probe_tags[16*lane+:16],probe_classes[2*lane+:2],probe_end[lane]}=
            {1'b1,tag,class_id,ending};
        do @(posedge probe_clk[lane]); while(!probe_ready[lane]);
        @(negedge probe_clk[lane]);
        probe_valid[lane]=0;
    endtask

    initial begin
        logic [63:0] expected_span,expected_gap;
        #1 power_reset=1;
        repeat(10) @(negedge ref_clk);
        power_reset=0;
        wait(&probe_ready);
        control(1);
        probe(0,16'h91,3,0);
        repeat(5) @(negedge ref_clk);
        probe(1,16'h91,3,1);
        repeat(4) @(negedge ref_clk);
        probe(1,16'h91,1,0);
        repeat(5) @(negedge ref_clk);
        probe(2,16'h91,1,1);
        wait(m_valid);
        @(negedge ref_clk);
        expected_span=second_leg[191:128]-first_leg[255:192];
        expected_gap=second_leg[255:192]-first_leg[191:128];
        if(!topology_valid || matched_count!=2 || {m_status,m_epoch,m_tag,m_present,m_seams_present}
            !=={3'd0,8'd0,16'h91,2'b11,1'b1} ||
            {m_starts,m_stops,m_stage_ticks,m_span,m_seam_sum,m_seams} !==
            {second_leg[255:192],first_leg[255:192],second_leg[191:128],first_leg[191:128],
             second_leg[127:64],first_leg[127:64],expected_span,expected_gap,expected_gap} ||
             m_stage_sum+m_seam_sum!=m_span ||
             {m_peak_stage,m_peak_ticks} !== (first_leg[127:64]>=second_leg[127:64] ?
                                               {1'b0,first_leg[127:64]} : {1'b1,second_leg[127:64]}))
            $fatal(1,"attribution disagrees with native reports: status=%0d mask=%b matched=%0d span=%0d/%0d gap=%0d/%0d",
                   m_status,m_present,matched_count,m_span,expected_span,m_seam_sum,expected_gap);
        m_ready=1;
        @(negedge ref_clk);
        m_ready=0;
        probe(0,16'h92,3,0);
        repeat(5) @(negedge ref_clk);
        probe(1,16'h92,3,1);
        wait(fence_samples==1);
        control(9);
        wait(m_valid);
        @(negedge ref_clk);
        if(event_epoch!=1 || {m_status,m_epoch,m_tag,m_present} !== {3'd2,8'd0,16'h92,2'b01})
            $fatal(1,"native epoch fence did not close partial operation");
        $display("PASS native attribution: two cross-clock stages, span=%0d seam=%0d, real MMIO fence",
                 expected_span,expected_gap);
        $finish;
    end

    initial begin #80000; $fatal(1,"native attribution timeout"); end
endmodule

`default_nettype wire
