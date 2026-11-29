`timescale 1ns/1ps
`default_nettype none

module tb_latency_receipt_bounds #(
    parameter integer ADDRESS_W=2,
    parameter logic [63:0] MAX_EVIDENCE_AGE=63
);
    bit clk=0,rst=1;
    always #5 clk=!clk;
    logic active=0,observation_valid=0,event_valid=0,m_ready=0;
    logic [63:0] now_tick=0,deadline=0;
    logic [7:0] active_epoch=0,event_epoch=0;
    logic [127:0] observation_data=0;
    logic [319:0] event_data=0;
    wire m_valid;
    wire [2:0] m_status;
    wire [1:0] m_found;
    wire [7:0] m_epoch;
    wire [319:0] m_event;
    wire [63:0] m_report_tick,m_deadline,m_start_receipt,m_stop_receipt,seen,queued,lost;
    wire signed [64:0] m_lower,m_upper;
    latency_receipt_bounds #(.ADDRESS_W(ADDRESS_W),.MAX_EVIDENCE_AGE(MAX_EVIDENCE_AGE)) dut (.*);

    logic exp_valid;
    logic [2:0] exp_status;
    logic [1:0] exp_found;
    logic [7:0] exp_epoch;
    logic [319:0] exp_event;
    logic [63:0] exp_tick,exp_deadline,exp_start,exp_stop,exp_seen,exp_queued,exp_lost;
    logic signed [64:0] exp_lower,exp_upper;
    integer rows=0,held=0,signed_edges=0;
    logic [5:0] exercised=0;
    string vector_path;

    initial begin
        integer fd,n;
        if (!$value$plusargs("vectors=%s",vector_path)) $fatal(1,"supply +vectors");
        fd=$fopen(vector_path,"r");
        if (!fd) $fatal(1,"could not open receipt vector tape");
        while (!$feof(fd)) begin
            @(negedge clk);
            n=$fscanf(fd,{"%h %h %h %h %h %h %h %h %h %h %h ",
                          "%h %h %h %h %h %h %h %h %h %h %h %h %h %h\n"},
                      rst,now_tick,active,active_epoch,observation_valid,observation_data,event_valid,event_epoch,
                      event_data,deadline,m_ready,exp_valid,exp_status,exp_found,exp_epoch,exp_event,
                      exp_tick,exp_deadline,exp_start,exp_stop,exp_lower,exp_upper,exp_seen,exp_queued,exp_lost);
            if (n!=25) $fatal(1,"bad input vector %0d fields=%0d",rows,n);
            #1;
            if (!rst) begin
                if ({seen,queued,lost} !== {exp_seen,exp_queued,exp_lost} || m_valid !== exp_valid)
                    $fatal(1,"counter or availability mismatch at %0d",rows);
                if (m_valid) begin
                    if ({m_status,m_found,m_epoch,m_event,m_report_tick,m_deadline,m_start_receipt,
                         m_stop_receipt,m_lower,m_upper} !==
                        {exp_status,exp_found,exp_epoch,exp_event,exp_tick,exp_deadline,exp_start,
                         exp_stop,exp_lower,exp_upper})
                        $fatal(1,"bound mismatch at %0d. status=%0d/%0d ends=%h/%h lower=%0d/%0d upper=%0d/%0d",
                               rows,m_status,exp_status,m_found,exp_found,m_lower,exp_lower,m_upper,exp_upper);
                    exercised[m_status]=1;
                    if (!m_ready) held++;
                    if (m_lower<0) signed_edges++;
                end
            end
            rows++;
        end
        $fclose(fd);
        if (exercised!==6'h3f || held<10 || !signed_edges)
            $fatal(1,"insufficient receipt evidence coverage reasons=%b held=%0d signed=%0d",
                   exercised,held,signed_edges);
        $display("PASS receipt brackets: %0d exact pin edges, %0d held edges, %0d negative lower bounds",
                 rows,held,signed_edges);
        $finish;
    end
endmodule
`default_nettype wire
