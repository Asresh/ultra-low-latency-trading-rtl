`timescale 1ns/1ps
`default_nettype none

module tb_latency_observation_native #(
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

    logic cfg_valid=0,cfg_enable=1;
    wire cfg_ready,cfg_error,armed,collecting_post;
    wire [31:0] generation;
    logic [2:0] cfg_pre=0,cfg_post=0;
    logic [63:0] cfg_post_ticks=0;
    wire [1:0] frozen_windows;
    wire [639:0] counters;
    wire m_valid,m_first,m_last;
    logic m_ready=0;
    wire [319:0] m_data;
    localparam logic [32:0] KEY = {1'b1,8'd1,8'd3,16'h00a5};
    latency_observation_capture #(.ADDRESS_W(2)) recorder (
        .clk(ref_clk),.rst(observation_reset),.now_tick,.active(!epoch_exhausted),
        .active_epoch(event_epoch),.observation_valid,.observation_data,
        .cfg_valid,.cfg_ready,.cfg_enable,.cfg_match(KEY),.cfg_mask(33'h1ffffffff),
        .cfg_pre,.cfg_post,.cfg_post_ticks,.cfg_error,.generation,.armed,
        .collecting_post,.frozen_windows,.counters,.m_valid,.m_ready,.m_data,.m_first,.m_last
    );

    // Scoreboard each real local acceptance against its later merge
    // transaction; preserve independent receipt-time evidence for RAM output.
    logic [26:0] offered_key [0:2][0:63];
    logic [63:0] offered_at [0:2][0:63];
    integer sent [0:2] = '{0,0,0};
    integer crossed [0:2] = '{0,0,0};
    logic [319:0] observation_log [0:63];
    logic [63:0] receipt_tick [0:63];
    integer observations=0, matched_reports=0, phase=0;
    wire [63:0] blocked = counters[319:256];
    wire [63:0] missed = counters[511:448];
    wire [63:0] stale = counters[255:192];
    wire [15:0] native_tag = observation_data[87:72];
    wire [7:0] crossed_epoch = observation_data[127:120];
    wire [7:0] displayed_reason = m_first ? m_data[279:272] : 8'hff;
    string wave_path,capture_path;
    integer capture_file=0;

    always @(posedge ref_clk) if (!observation_reset) begin
        if (capture_file && m_valid && m_ready)
            $fdisplay(capture_file,"%0d %0d %080h",m_first,m_last,m_data);
        if (event_valid && event_ready && event_data[319:317] == 1)
            matched_reports++;
        if (observation_valid) begin
            integer lane, ix, half_period, maximum_delay;
            logic [63:0] age;
            lane = int'(observation_data[71:64]);
            if (lane >= 3 || crossed[lane] >= sent[lane])
                $fatal(1,"merge exposed unexpected observation");
            ix = crossed[lane];
            if ({observation_data[96],observation_data[89:88],observation_data[87:72],8'(lane)}
                !== offered_key[lane][ix] || observation_data[119:97] != 0 ||
                observation_data[95:90] != 0)
                $fatal(1,"native observation moved the tuple from clock %0d",lane);
            half_period = lane == 0 ? HALF0 : lane == 1 ? HALF1 : HALF2;
            maximum_delay = (6*half_period+9)/10+1;
            age = offered_at[lane][ix]-observation_data[63:0];
            if (age > 64'(maximum_delay))
                $fatal(1,"probe sampled tick %0d too old at acceptance %0d, limit %0d",
                       observation_data[63:0],offered_at[lane][ix],maximum_delay);
            observation_log[observations] = {64'(observations),now_tick,observation_data,64'b0};
            receipt_tick[observations] = now_tick;
            observations++;
            crossed[lane]++;
        end
    end

    task automatic policy(input logic [2:0] pre,post,input logic [63:0] lifetime);
        @(negedge ref_clk);
        {cfg_valid,cfg_pre,cfg_post,cfg_post_ticks} = {1'b1,pre,post,lifetime};
        @(negedge ref_clk);
        if (!cfg_ready || cfg_error)
            $fatal(1,"native recorder policy rejected");
        cfg_valid=0;
    endtask

    task automatic send_probe(input integer lane,input logic [15:0] tag,
                              input logic [1:0] class_id,input logic ending);
        @(negedge probe_clk[lane]);
        {probe_valid[lane],probe_tags[16*lane+:16],probe_classes[2*lane+:2],probe_end[lane]} =
            {1'b1,tag,class_id,ending};
        do @(posedge probe_clk[lane]); while (!probe_ready[lane]);
        offered_key[lane][sent[lane]] = {ending,class_id,tag,8'(lane)};
        offered_at[lane][sent[lane]] = now_tick;
        sent[lane]++;
        @(negedge probe_clk[lane]);
        probe_valid[lane]=0;
    endtask

    task automatic emit(input integer lane,input logic [15:0] tag,
                         input logic [1:0] class_id,input logic ending);
        integer next_observation;
        next_observation = observations + 1;
        send_probe(lane,tag,class_id,ending);
        wait (observations == next_observation);
        @(negedge ref_clk);
    endtask

    task automatic check_pins(input logic first,last,input logic [319:0] word);
        if ({m_valid,m_first,m_last,m_data} !== {1'b1,first,last,word})
            $fatal(1,"wrong frozen word: want %b/%b/%h got %b/%b/%b/%h",
                   first,last,word,m_valid,m_first,m_last,m_data);
    endtask

    task automatic read_word(input logic first,last,input logic [319:0] word,input integer hold_edges);
        repeat (hold_edges+1) begin
            check_pins(first,last,word);
            @(negedge ref_clk);
        end
        m_ready=1;
        @(negedge ref_clk);
        m_ready=0;
    endtask

    task automatic drain(input integer identifier,base_seq,pre,post,
                        input logic [7:0] epoch,reason,input integer own_generation);
        integer seq;
        logic [319:0] expected_header;
        seq = base_seq + pre;
        expected_header = {32'h4c4f4231,8'd1,reason,epoch,8'b0,32'(own_generation),
                           64'(seq),receipt_tick[seq],16'(pre),16'(post),64'(identifier)};
        read_word(1,0,expected_header,2);
        for (integer item=0;item<pre+post+1;item++)
            read_word(0,item==pre+post,observation_log[base_seq+item],item%3);
    endtask

    initial begin
        if ($value$plusargs("wave=%s",wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0,tb_latency_observation_native);
        end
        if ($value$plusargs("capture=%s",capture_path)) begin
            capture_file=$fopen(capture_path,"w");
            if (!capture_file)
                $fatal(1,"unable to open observation trace capture");
        end
        #1 power_reset=1;
        repeat (10) @(negedge ref_clk);
        power_reset=0;
        wait (&probe_ready);
        control(1);

        policy(2,1,96);
        phase=1;
        emit(0,'ha5,3,0);
        emit(2,'hb1,1,0);
        emit(1,'ha5,3,1);
        emit(2,'hb1,1,1);
        phase=2;
        emit(0,'ha5,3,0);
        emit(1,'ha5,3,1);
        emit(2,'hc2,1,0);
        if (frozen_windows != 2'b11 || matched_reports < 2)
            $fatal(1,"both captures were not frozen under native traffic");
        phase=3;
        emit(1,'ha5,3,1);
        emit(0,'hc3,2,0);
        emit(1,'ha5,3,1);
        if (blocked != 3 || missed != 2 || frozen_windows != 2'b11)
            $fatal(1,"native stopped or lost observations were counted inaccurately");
        drain(0,0,2,1,0,0,1);
        drain(1,4,1,1,0,0,1);

        phase=4;
        policy(0,3,256);
        emit(1,'ha5,3,1);
        repeat (2) @(negedge ref_clk);
        event_ready=0;
        emit(0,'hde,2,1);
        if (!event_valid || !collecting_post)
            $fatal(1,"failed to hold the native correlation result");
        send_probe(2,'h9e,1,0);
        repeat (5) @(negedge ref_clk);
        if (observations != 12)
            $fatal(1,"expected raw observation to remain in native FIFO");
        control(9);
        wait (observations == 13);
        @(negedge ref_clk);
        event_ready=1;
        if (event_epoch != 1 || stale != 1 || observation_log[12][191:184] != 0 || !m_valid || collecting_post)
            $fatal(1,"real native epoch fence did not account for old FIFO evidence");
        drain(2,10,0,1,0,2,2);

        phase=5;
        policy(0,2,12);
        emit(1,'ha5,3,1);
        wait (m_valid);
        @(negedge ref_clk);
        drain(3,13,0,0,1,1,3);
        if (observations != 14 || frozen_windows != 0 || counters[63:0] != 14 ||
            counters[639:576] != 4 || !armed)
            $fatal(1,"wrong native capture end state");
        $display("PASS passive native observations: %0d accepted, %0d blocked, %0d blocked matches, %0d stale, clocks 10/%0d/%0d/%0d",
                 observations,blocked,missed,stale,2*HALF0,2*HALF1,2*HALF2);
        if (capture_file) $fclose(capture_file);
        $finish;
    end

    initial begin #80000; $fatal(1,"native observation capture timeout"); end
endmodule

`default_nettype wire
