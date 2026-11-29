`timescale 1ns/1ps
`default_nettype none

module tb_latency_observation_capture #(
    parameter integer ADDRESS_W=2
);
    logic clk=0;
    always #5 clk=!clk;
    logic rst=1, active=0, observation_valid=0, cfg_valid=0, cfg_enable=0, m_ready=0;
    logic [63:0] now_tick=0, cfg_post_ticks=0;
    logic [7:0] active_epoch=0;
    logic [127:0] observation_data=0;
    logic [32:0] cfg_match=0,cfg_mask=0;
    logic [ADDRESS_W:0] cfg_pre=0,cfg_post=0;
    wire cfg_ready,cfg_error,armed,collecting_post,m_valid,m_first,m_last;
    wire [31:0] generation;
    wire [1:0] frozen_windows;
    wire [639:0] counters;
    wire [319:0] m_data;
    latency_observation_capture #(.ADDRESS_W(ADDRESS_W)) dut (.*);

    logic expected_valid,expected_first,expected_last,expected_error,expected_armed,expected_post;
    logic [319:0] expected_data;
    logic [639:0] expected_counters;
    logic [31:0] expected_generation;
    logic [1:0] expected_windows;
    integer rows=0, headers=0, received=0, stalled=0;
    string vector_path;
    initial begin
        integer fd, read_count;
        if (!$value$plusargs("vectors=%s",vector_path))
            $fatal(1,"must supply observation vector path");
        fd=$fopen(vector_path,"r");
        if (!fd)
            $fatal(1,"could not open vector tape");
        while (!$feof(fd)) begin
            @(negedge clk);
            read_count=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,now_tick,active,active_epoch,observation_valid,observation_data,cfg_valid,cfg_enable,
                cfg_match,cfg_mask,cfg_pre,cfg_post,cfg_post_ticks,m_ready,expected_valid,expected_first,
                expected_last,expected_data,expected_counters,expected_error,expected_generation,
                expected_armed,expected_post,expected_windows);
            if (read_count != 24)
                $fatal(1,"short observation vector line %0d",rows);
            #1;
            if ({cfg_ready,m_valid,m_first,m_last} !== {!rst,expected_valid,expected_first,expected_last})
                $fatal(1,"row %0d moved the output framing or cfg_ready",rows);
            if (m_valid && m_data !== expected_data)
                $fatal(1,"row %0d data mismatch: expected %h got %h",rows,expected_data,m_data);
            if (!rst && ({counters,cfg_error,generation,armed,collecting_post} !==
                {expected_counters,expected_error,expected_generation,expected_armed,expected_post} ||
                2'($countones(frozen_windows)) !== expected_windows))
                $fatal(1,"row %0d control/counter mismatch: expected %h got %h",rows,expected_counters,counters);
            if (m_valid && m_ready) begin
                received++;
                if (m_first)
                    headers++;
            end
            if (m_valid && !m_ready)
                stalled++;
            rows++;
        end
        $fclose(fd);
        if (headers < 8 || stalled < 8)
            $fatal(1,"insufficient drain/hold coverage");
        $display("PASS observation capture coverage: %0d cycles, %0d headers, %0d words, %0d held edges",
                 rows,headers,received,stalled);
        $finish;
    end
endmodule

`default_nettype wire
