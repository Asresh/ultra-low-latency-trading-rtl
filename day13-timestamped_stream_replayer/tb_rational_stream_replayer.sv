`timescale 1ns/1ps
`default_nettype none

module tb_rational_stream_replayer #(
    parameter integer DEPTH=4,
    localparam integer COUNT_W=$clog2(DEPTH+1)
);
    logic clk=0, rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0, cfg_last=0, m_ready=0, rsp_ready=0;
    logic [2:0] cfg_op=0;
    logic [31:0] cfg_tick=0,cfg_gap=0;
    logic [63:0] cfg_data=0,wall_tick=0;
    logic [7:0] cfg_keep=0;
    logic [15:0] cfg_tag=0,cfg_repeats=0;
    logic [15:0] cfg_rate_integer=0,cfg_rate_fraction=0,cfg_rate_denominator=1;
    wire cfg_ready,rsp_valid,m_valid,m_last,active,paused,done,clock_fault;
    wire [COUNT_W-1:0] rsp_length;
    wire [3:0] rsp_status;
    wire [63:0] m_data,m_offered_wall,run_start_wall,fault_expected,fault_observed;
    wire [7:0] m_keep;
    wire [15:0] m_tag,m_pass,clock_phase;
    wire [47:0] m_due,m_offered,now_tick;
    wire [31:0] emitted_beats,emitted_packets,late_beats,completed_passes;
    rational_stream_replayer #(.DEPTH(DEPTH)) dut (.*);

    logic want_ready,want_response,want_valid,want_last,want_active,want_pause,want_done,want_fault;
    logic [3:0] want_status;
    logic [COUNT_W-1:0] want_length;
    logic [63:0] want_data,want_offered_wall,want_start_wall,want_expected,want_observed;
    logic [7:0] want_keep;
    logic [15:0] want_tag,want_pass,want_phase;
    logic [47:0] want_due,want_offered,want_tick;
    logic [31:0] want_beats,want_packets,want_late,want_passes;
    wire [264:0] offer = {m_data,m_keep,m_last,m_tag,m_due,m_offered,m_pass,m_offered_wall};
    wire [264:0] expected_offer =
        {want_data,want_keep,want_last,want_tag,want_due,want_offered,want_pass,want_offered_wall};
    logic was_stalled=0,last_fault=0;
    logic [264:0] held_offer=0;
    logic [63:0] previous_wall=0;
    integer rows=0, beats=0, holds=0, faults=0, wraps=0, rejects=0, rate_steps=0;
    string vector_path,wave_path;

    task automatic compare;
        if (cfg_ready !== want_ready)
            $fatal(1,"edge %0d config ready differs",rows);
        if ({rsp_valid,m_valid,active,paused,done,now_tick,clock_phase,clock_fault} !==
            {want_response,want_valid,want_active,want_pause,want_done,want_tick,want_phase,want_fault})
            $fatal(1,"edge %0d timing/control mismatch, now=%0d expected=%0d phase=%0d/%0d active/pause/done/fault=%b%b%b%b",
                    rows,now_tick,want_tick,clock_phase,want_phase,active,paused,done,clock_fault);
        if ({run_start_wall,fault_expected,fault_observed} !==
            {want_start_wall,want_expected,want_observed})
            $fatal(1,"edge %0d clock anchor or first bad sample moved",rows);
        if (rsp_valid && {rsp_status,rsp_length} !== {want_status,want_length})
            $fatal(1,"edge %0d config response %0d/%0d expected %0d/%0d",
                    rows,rsp_status,rsp_length,want_status,want_length);
        if (m_valid && offer !== expected_offer)
            $fatal(1,"edge %0d paced beat mismatch: due/tick/wall=%0d/%0d/%h expected=%0d/%0d/%h",
                    rows,m_due,m_offered,m_offered_wall,want_due,want_offered,want_offered_wall);
        if (was_stalled && (!m_valid || offer !== held_offer))
            $fatal(1,"edge %0d beat changed under backpressure",rows);
        if ({emitted_beats,emitted_packets,late_beats,completed_passes} !==
            {want_beats,want_packets,want_late,want_passes})
            $fatal(1,"edge %0d native counters differ",rows);
        if (active && previous_wall == '1 && wall_tick == 0)
            wraps++;
        if (rsp_valid && rsp_ready && rsp_status >= 11) rejects++;
        if (!last_fault && clock_fault) faults++;
        if (active && clock_phase != 0) rate_steps++;
        if (m_valid && m_ready) beats++;
        if (m_valid && !m_ready) holds++;
        was_stalled=m_valid && !m_ready;
        held_offer=offer;
        last_fault=clock_fault;
    endtask

    initial begin
        integer fd,count;
        if (!$value$plusargs("vectors=%s",vector_path))
            $fatal(1,"must specify paced replay vector tape");
        if ($value$plusargs("wave=%s",wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0,tb_rational_stream_replayer);
        end
        fd=$fopen(vector_path,"r");
        if (!fd) $fatal(1,"could not open vector tape");
        while (!$feof(fd)) begin
            @(negedge clk);
            count=$fscanf(fd,{ "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h ",
                "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n"},
                rst,wall_tick,cfg_valid,cfg_op,cfg_tick,cfg_data,cfg_keep,cfg_last,cfg_tag,cfg_repeats,
                cfg_gap,cfg_rate_integer,cfg_rate_fraction,cfg_rate_denominator,rsp_ready,m_ready,
                want_ready,want_response,want_status,want_length,want_valid,want_data,want_keep,want_last,
                want_tag,want_due,want_offered,want_pass,want_offered_wall,want_active,want_pause,want_done,
                want_tick,want_phase,want_start_wall,want_fault,want_expected,want_observed,
                want_beats,want_packets,want_late,want_passes);
            if (count != 42)
                $fatal(1,"edge %0d incomplete vector, got %0d fields",rows,count);
            #1;
            if (!rst)
                compare();
            else begin
                was_stalled=0;
                last_fault=0;
            end
            previous_wall=wall_tick;
            rows++;
        end
        $fclose(fd);
        if (beats < 3 || holds < 5 || faults < 2 || wraps < 2 || rejects < 5 || rate_steps < 12)
            $fatal(1,"poor coverage: beats=%0d held=%0d faults=%0d wraps=%0d errors=%0d fractional=%0d",
                    beats,holds,faults,wraps,rejects,rate_steps);
        $display("PASS rational replay: %0d exact pin edges, %0d beats, %0d held edges, %0d wall fences, %0d intact wraps",
                 rows,beats,holds,faults,wraps);
        $finish;
    end
endmodule

`default_nettype wire
