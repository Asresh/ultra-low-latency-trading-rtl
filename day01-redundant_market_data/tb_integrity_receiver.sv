`timescale 1ns/1ps
`default_nettype none

module tb_integrity_receiver;
    localparam integer SLOTS=2, KEY_W=2, SLOT_W=1, EPOCH_W=3, WAIT_W=4;
    localparam integer MESSAGE_BYTES=32, WINDOW=4, RETIRED=3, TICK_W=12, DEPTH=3;
    localparam integer OFFSET_W=$clog2(MESSAGE_BYTES+1);
    localparam integer EVIDENCE_W=EPOCH_W+156+2*TICK_W+2*OFFSET_W;
    localparam integer FLAGS_HI=EVIDENCE_W-EPOCH_W-64-6-1;
    logic clk=0, rst=1;
    always #5 clk=~clk;

    logic cfg_valid=0;
    wire cfg_ready, ack_valid, ack_active;
    logic [KEY_W-1:0] cfg_slot;
    logic [EPOCH_W-1:0] cfg_expected_epoch;
    logic [79:0] cfg_session;
    logic [63:0] cfg_sequence;
    wire [1:0] ack_status;
    wire [KEY_W-1:0] ack_slot;
    wire [EPOCH_W-1:0] ack_epoch;

    logic [2:0] source_valid=0, source_first=0, source_last=0;
    wire [2:0] source_ready;
    logic [191:0] source_data=0;
    logic [23:0] source_keep=0;
    logic [3*KEY_W-1:0] source_slot=0;
    wire [1:0] feed_valid,feed_ready,feed_first,feed_last,feed_repair;
    wire [127:0] feed_data;
    wire [15:0] feed_keep;
    wire [2*KEY_W-1:0] feed_slots;

    assign {feed_valid[0],feed_first[0],feed_last[0],feed_data[63:0],feed_keep[7:0],
            feed_slots[KEY_W-1:0],feed_repair[0]}={
        source_valid[0],source_first[0],source_last[0],source_data[63:0],source_keep[7:0],
        source_slot[KEY_W-1:0],1'b0
    };
    assign source_ready[0]=feed_ready[0];
    mold_repair_lane_mux_with_source #(.KEY_W(KEY_W)) line_b (
        .clk,.rst,.s_valid(source_valid[2:1]),.s_ready(source_ready[2:1]),
        .s_data(source_data[191:64]),.s_keep(source_keep[23:8]),.s_first(source_first[2:1]),
        .s_last(source_last[2:1]),.s_slot(source_slot[3*KEY_W-1:KEY_W]),
        .m_valid(feed_valid[1]),.m_ready(feed_ready[1]),.m_data(feed_data[127:64]),
        .m_keep(feed_keep[15:8]),.m_first(feed_first[1]),.m_last(feed_last[1]),
        .m_slot(feed_slots[2*KEY_W-1:KEY_W]),.m_repair(feed_repair[1])
    );

    wire event_valid;
    logic event_ready=1;
    wire [SLOT_W-1:0] event_slot;
    wire [EPOCH_W-1:0] event_epoch;
    wire [587:0] event_data;
    wire integrity_valid, integrity_suspect;
    wire [SLOT_W-1:0] integrity_slot;
    wire [EVIDENCE_W-1:0] integrity_data;
    logic integrity_ready=1;
    logic [KEY_W-1:0] monitor_slot=0;
    logic [3:0] integrity_stats_index=0;
    wire [31:0] integrity_stats_data;
    wire [63:0] output_sequence=event_data[583:520];
    wire [EPOCH_W-1:0] evidence_epoch=integrity_data[EVIDENCE_W-1-:EPOCH_W];
    wire [63:0] evidence_sequence=integrity_data[EVIDENCE_W-EPOCH_W-1-:64];
    wire [1:0] evidence_source=integrity_data[EVIDENCE_W-EPOCH_W-65-:2];
    wire late_evidence=integrity_valid && integrity_data[FLAGS_HI];
    wire peer_difference=integrity_valid && integrity_data[FLAGS_HI-5];

    integrity_market_data #(
        .SLOTS(SLOTS),.PACKET_BYTES(128),.MESSAGE_BYTES(MESSAGE_BYTES),.BLOCKS(8),
        .WINDOW(WINDOW),.GAP_TICKS(64),.EPOCH_W(EPOCH_W),.WAIT_W(WAIT_W),
        .RETIRED_HISTORY(RETIRED),.EVIDENCE_DEPTH(DEPTH),.TICK_W(TICK_W)
    ) dut (
        .clk,.rst,.cfg_valid,.cfg_ready,.cfg_slot,.cfg_expected_epoch,
        .cfg_enable(1'b1),.cfg_force(1'b0),.cfg_session,.cfg_sequence,.cfg_request_spacing(WAIT_W'(0)),
        .ack_valid,.ack_ready(1'b1),.ack_status,.ack_slot,.ack_epoch,.ack_active,.ack_cut_lanes(),
        .feed_valid,.feed_ready,.feed_data,.feed_keep,.feed_first,.feed_last,.feed_slots,.feed_repair,
        .event_valid,.event_ready,.event_slot,.event_epoch,.event_data,
        .request_valid(),.request_ready(1'b1),.request_slot(),.request_epoch(),.request_data(),
        .monitor_slot,.monitor_snapshot(1'b0),.monitor_index(4'd0),
        .monitor_valid(),.monitor_active(),.monitor_fenced(),.monitor_epoch(),.monitor_session(),
        .monitor_expected(),.monitor_high_water(),.monitor_gap(),.monitor_end(),.monitor_occupancy(),
        .monitor_statistic(),.monitor_peak(),.monitor_cooldown(),.monitor_packets(),
        .monitor_events(),.monitor_requests(),.discarded_packets(),
        .integrity_valid,.integrity_ready,.integrity_slot,.integrity_data,
        .integrity_stats_index,.integrity_stats_data,.integrity_suspect
    );

    integer trace, tape, cycle=0, input_edges=0, evidence_records=0, market_records=0;
    always @(posedge clk) begin
        cycle <= cycle+1;
        if (!rst) begin
            if (cycle>22000) $fatal(1,"timeout driving real MoldUDP traffic");
            $fdisplay(trace,"I %0d %h %h %h %h",cycle,integrity_ready,integrity_valid,integrity_slot,integrity_data);
            if (event_valid && event_ready) begin
                $fdisplay(trace,"E %0d %h %h %h",cycle,event_slot,event_epoch,event_data);
                market_records++;
            end
            if (integrity_valid && integrity_ready)
                evidence_records++;
        end
    end
    for (genvar lane=0; lane<SLOTS; lane++) begin : trace_copy
        wire store=dut.receivers[lane].unused_observe_store;
        wire duplicate=dut.receivers[lane].unused_observe_duplicate;
        wire stale=dut.receivers[lane].unused_observe_stale;
        wire [1:0] kind=store ? 2'd1 : duplicate ? 2'd2 : stale ? 2'd3 : 2'd0;
        always @(posedge clk) begin
            if (!rst && (kind!=0 || dut.install[lane]))
                $fdisplay(trace,"T %0d %h %h %h %h %h %h %h %h %h",cycle,lane,
                    dut.receivers[lane].epoch,dut.install[lane],dut.expected[lane],kind,
                    dut.receivers[lane].unused_observe_source,dut.receivers[lane].unused_observe_sequence,
                    dut.receivers[lane].unused_observe_length,dut.receivers[lane].unused_observe_body);
        end
    end

    string folder, waves;
    integer kind, num, source;
    logic [127:0] x[0:5];
    initial begin
        if (!$value$plusargs("out=%s",folder)) $fatal(1,"expected +out=folder");
        if ($value$plusargs("wave=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(0,tb_integrity_receiver);
        end
        tape=$fopen({folder,"/native-vectors.txt"},"r");
        trace=$fopen({folder,"/native-trace.txt"},"w");
        if (tape==0 || trace==0) $fatal(1,"cannot open native fixtures");
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(tape)) begin
            num=$fscanf(tape,"%d %h %h %h %h %h %h\n",kind,x[0],x[1],x[2],x[3],x[4],x[5]);
            if (num!=7) $fatal(1,"malformed wire vector at %0d",input_edges);
            input_edges++;
            case (kind)
                0: begin
                    {cfg_slot,cfg_expected_epoch,cfg_session,cfg_sequence} =
                      {KEY_W'(x[0]),EPOCH_W'(x[1]),80'(x[2]),64'(x[3])};
                    cfg_valid=1;
                    do @(posedge clk); while (!cfg_ready);
                    @(negedge clk);
                    cfg_valid=0;
                    while (!ack_valid) @(negedge clk);
                    if (ack_status!=0 || ack_slot!=cfg_slot || ack_epoch!=cfg_expected_epoch+1'b1 || !ack_active)
                        $fatal(1,"native epoch installation failed for slot %0d",cfg_slot);
                    @(negedge clk);
                end
                1: begin
                    source=int'(x[0]);
                    source_valid[source]=1;
                    source_slot[source*KEY_W+:KEY_W]=KEY_W'(x[1]);
                    source_data[source*64+:64]=64'(x[2]);
                    source_keep[source*8+:8]=8'(x[3]);
                    source_first[source]=x[4][1];
                    source_last[source]=x[4][0];
                    do @(posedge clk); while (!source_ready[source]);
                    @(negedge clk);
                    source_valid[source]=0;
                end
                2: repeat (int'(x[0])) @(negedge clk);
                3: begin
                    integrity_ready=x[0][0];
                    event_ready=x[1][0];
                    @(negedge clk);
                end
                4: begin
                    monitor_slot=KEY_W'(x[0]);
                    integrity_stats_index=4'(x[1]);
                    @(posedge clk);
                    $fdisplay(trace,"S %0d %h %h %h %h",cycle,monitor_slot,integrity_stats_index,
                              integrity_stats_data,integrity_suspect);
                    @(negedge clk);
                end
                default: $fatal(1,"unknown receiver action");
            endcase
        end
        $fclose(tape);
        $fclose(trace);
        if (evidence_records<5 || market_records<5) $fatal(1,"missing integrated outputs");
        $display("PASS native copy integrity: %0d clocks, %0d evidence transfers and %0d market events",
                 cycle,evidence_records,market_records);
        $finish;
    end
endmodule

`default_nettype wire
