`timescale 1ns/1ps
`default_nettype none

module tb_latency_receipt_native #(
    parameter integer HALF0=3, HALF1=7, HALF2=11
);
    logic ref_clk=0,power_reset=0;
    logic [2:0] probe_clk=0;
    always #5 ref_clk=!ref_clk;
    always #HALF0 probe_clk[0]=!probe_clk[0];
    always #HALF1 probe_clk[1]=!probe_clk[1];
    always #HALF2 probe_clk[2]=!probe_clk[2];
    logic [2:0] probe_valid=0,probe_end=0;
    logic [47:0] probe_tags=0;
    logic [5:0] probe_classes=0;
    wire [2:0] probe_ready;
    logic s_awvalid=0,s_wvalid=0,s_bready=0;
    logic [31:0] s_wdata=0;
    wire s_awready,s_wready,s_bvalid;
    wire [1:0] s_bresp;
    wire event_valid,epoch_exhausted,observation_reset,observation_valid;
    wire [127:0] observation_data;
    logic event_ready=1;
    wire [319:0] event_data;
    wire [7:0] event_epoch;
    wire [63:0] now_tick;
    multiclock_latency_telemetry_observed #(.PROBES(3),.FIFO_ADDRESS_W(2),.TABLE_INDEX_W(3),
        .HIST_BINS(12),.TRACE_ADDRESS_W(3)) native (
        .ref_clk,.power_reset,.pps_async(1'b0),.probe_clk,.probe_valid,.probe_ready,
        .probe_tags,.probe_classes,.probe_end,
        .s_awaddr(12'h008),.s_awvalid,.s_awready,.s_wdata,.s_wstrb(4'hf),.s_wvalid,.s_wready,
        .s_bresp,.s_bvalid,.s_bready,.s_araddr(12'b0),.s_arvalid(1'b0),.s_arready(),
        .s_rdata(),.s_rresp(),.s_rvalid(),.s_rready(1'b1),
        .event_valid,.event_ready,.event_data,.event_epoch,
        .observation_reset,.observation_valid,.observation_data,
        .hist_valid(),.hist_ready(1'b1),.hist_word(),.hist_first(),.hist_last(),
        .trace_valid(),.trace_ready(1'b1),.trace_word(),.trace_first(),.trace_last(),
        .pps_valid(),.pps_ready(1'b1),.pps_ticks(),.pps_nanoseconds(),.now_tick,.now_ns(),.epoch_exhausted
    );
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

    logic [63:0] deadline=0;
    logic m_ready=0;
    wire m_valid;
    wire [2:0] m_status;
    wire [1:0] m_found;
    wire [7:0] m_epoch;
    wire [319:0] m_event;
    wire [63:0] m_report_tick,m_deadline,m_start_receipt,m_stop_receipt,seen,queued,lost;
    wire signed [64:0] m_lower,m_upper;
    latency_receipt_bounds #(.ADDRESS_W(2),.MAX_EVIDENCE_AGE(64'd256)) analyzer (
        .clk(ref_clk),.rst(observation_reset),.now_tick,.active(!epoch_exhausted),.active_epoch(event_epoch),
        .observation_valid,.observation_data,.event_valid(event_valid && event_ready),.event_epoch,.event_data,
        .deadline,.m_valid,.m_ready,.m_status,.m_found,.m_epoch,.m_event,.m_report_tick,.m_deadline,
        .m_start_receipt,.m_stop_receipt,.m_lower,.m_upper,.seen,.queued,.lost
    );
    logic [63:0] true_start [0:255], true_stop [0:255];
    logic [63:0] raw_start [0:255], raw_stop [0:255];
    logic [63:0] seen_start [0:255], seen_stop [0:255];
    logic [319:0] last_match;
    integer observations=0,match_count=0,phase=0;
    wire [15:0] report_tag=m_event[308:293];
    wire [63:0] sampled_duration=m_event[127:64];
    string wave_path,capture_path;
    integer capture_file=0;
    logic [760:0] held_evidence;
    bit waiting_output=0;
    wire [760:0] result_pins={m_status,m_found,m_epoch,m_event,m_report_tick,m_deadline,m_start_receipt,
                             m_stop_receipt,m_lower,m_upper,42'b0};

    always @(posedge ref_clk) if (!observation_reset) begin
        if (capture_file && m_valid && m_ready)
            $fdisplay(capture_file,"%0d %0d %0d %016h %016h %016h %016h %017h %017h %080h",
                      m_epoch,m_status,m_found,m_report_tick,m_deadline,m_start_receipt,m_stop_receipt,
                      m_lower,m_upper,m_event);
        if (observation_valid) begin
            integer slot;
            slot=int'(observation_data[79:72]);
            if (observation_data[96]) begin
                seen_stop[slot]=now_tick;
                raw_stop[slot]=observation_data[63:0];
            end else begin
                seen_start[slot]=now_tick;
                raw_start[slot]=observation_data[63:0];
            end
            observations++;
        end
        if (event_valid && event_ready && event_data[319:317]==1) begin
            last_match=event_data;
            match_count++;
        end
        if (waiting_output && (!m_valid || result_pins !== held_evidence))
            $fatal(1,"native report stall or epoch changed the held bracket");
        waiting_output=m_valid && !m_ready;
        held_evidence=result_pins;
    end

    task automatic emit(input integer lane,slot,input bit ending);
        integer target;
        target=observations+1;
        @(negedge probe_clk[lane]);
        {probe_valid[lane],probe_tags[16*lane+:16],probe_classes[2*lane+:2],probe_end[lane]}=
            {1'b1,16'(slot),2'd1,ending};
        do @(posedge probe_clk[lane]); while (!probe_ready[lane]);
        if (ending)
            true_stop[slot]=now_tick;
        else
            true_start[slot]=now_tick;
        @(negedge probe_clk[lane]);
        probe_valid[lane]=0;
        wait (observations==target);
        @(negedge ref_clk);
    endtask

    task automatic pair(input integer slot,src,dst,gap,input logic [63:0] limit);
        deadline=limit;
        emit(src,slot,0);
        repeat (gap) @(negedge ref_clk);
        emit(dst,slot,1);
    endtask

    task automatic check_bounds(input integer slot,input logic [2:0] disposition,input logic [1:0] found);
        logic signed [64:0] exact_delta, lo, hi;
        if (!m_valid || report_tag!=16'(slot) || m_status!=disposition || m_found!=found ||
            m_event!==last_match)
            $fatal(1,"wrong receipt result tag=%h status=%0d/%0d evidence=%b",
                    report_tag,m_status,disposition,m_found);
        if (found==3) begin
            exact_delta=$signed({1'b0,true_stop[slot]})-$signed({1'b0,true_start[slot]});
            lo=$signed({1'b0,raw_stop[slot]})-$signed({1'b0,seen_start[slot]});
            hi=$signed({1'b0,seen_stop[slot]})-$signed({1'b0,raw_start[slot]});
            if (m_start_receipt!==seen_start[slot] || m_stop_receipt!==seen_stop[slot] ||
                m_lower!==lo || m_upper!==hi || m_lower>exact_delta || m_upper<exact_delta)
                $fatal(1,"measured native local acceptance outside exact bracket");
            if (raw_start[slot]>true_start[slot] || true_start[slot]>m_start_receipt ||
                raw_stop[slot]>true_stop[slot] || true_stop[slot]>m_stop_receipt)
                $fatal(1,"failed raw endpoint ordering evidence");
        end else if (m_lower!=0 || m_upper!=0 || m_start_receipt!=0 ||
                     m_stop_receipt!=seen_stop[slot]) begin
            $fatal(1,"missing endpoint was treated as a zero-age witness");
        end
    endtask

    task automatic check_and_pop(input integer slot,input logic [2:0] disposition, input logic [1:0] found);
        wait(m_valid);
        @(negedge ref_clk);
        check_bounds(slot,disposition,found);
        m_ready=1;
        @(negedge ref_clk);
        m_ready=0;
    endtask

    initial begin
        logic signed [64:0] lo,hi;
        if ($value$plusargs("wave=%s",wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0,tb_latency_receipt_native);
        end
        if ($value$plusargs("capture=%s",capture_path)) begin
            capture_file=$fopen(capture_path,"w");
            if (!capture_file) $fatal(1,"could not open bound capture");
        end
        #1 power_reset=1;
        repeat (10) @(negedge ref_clk);
        power_reset=0;
        wait(&probe_ready);
        control(1);

        phase=1;
        pair('h10,0,2,8,100);
        check_and_pop('h10,0,3);

        phase=2;
        pair('h11,2,0,18,0);
        check_and_pop('h11,1,3);

        phase=3;
        pair('h12,0,1,6,0);
        lo=$signed({1'b0,raw_stop['h12]})-$signed({1'b0,seen_start['h12]});
        hi=$signed({1'b0,seen_stop['h12]})-$signed({1'b0,raw_start['h12]});
        deadline=64'(lo<0 ? (hi/2) : ((lo+hi)/2));
        check_and_pop('h12,2,3);

        phase=4;
        emit(1,'h13,0);
        for (integer slot='h61;slot<'h66;slot++)
            emit(0,slot,0);
        emit(0,'h13,1);
        check_and_pop('h13,3,2);

        phase=5;
        pair('h14,1,2,10,100);
        wait(m_valid);
        @(negedge ref_clk);
        check_bounds('h14,0,3);
        pair('h15,2,0,12,100);
        wait(lost==1);
        control(9);
        if (event_epoch!=1 || m_epoch!=0 || report_tag!=16'h14 || !m_valid)
            $fatal(1,"held evidence did not survive native MMIO fence");
        @(negedge ref_clk);
        m_ready=1;
        @(negedge ref_clk);
        m_ready=0;
        repeat (14) @(negedge ref_clk);

        phase=6;
        pair('h16,0,2,8,100);
        wait(m_valid);
        @(negedge ref_clk);
        if (m_epoch!=1)
            $fatal(1,"fresh native match used the old evidence epoch");
        check_and_pop('h16,0,3);
        if (match_count!=7 || seen!=7 || queued!=6 || lost!=1)
            $fatal(1,"native continued-flow count mismatch");
        $display("PASS physical receipt bounds: 7 native matches, 1 diagnostic loss, clocks 10/%0d/%0d/%0d ns",
                 2*HALF0,2*HALF1,2*HALF2);
        if (capture_file) $fclose(capture_file);
        $finish;
    end
    initial begin #40000; $fatal(1,"native receipt evidence timeout"); end
endmodule
`default_nettype wire
