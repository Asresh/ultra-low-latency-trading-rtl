`timescale 1ns/1ps
`default_nettype none

module tb_latency_operation_attribution #(
    parameter integer STAGES=3,ROWS=5,
    localparam integer EPOCH_W=4,
    localparam integer STAGE_W=$clog2(STAGES),
    localparam integer OCC_W=$clog2(ROWS+1),
    localparam integer RESULT_W=3+EPOCH_W+16+STAGES+5*64+STAGE_W+3*STAGES*64+(STAGES-1)*65
);
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [63:0] now_tick=0;
    logic active=0,sample_valid=0,m_ready=0;
    logic [EPOCH_W-1:0] active_epoch=0,sample_epoch=0;
    logic [319:0] sample_data=0;
    wire [2:0] sample_status,m_status;
    wire [OCC_W-1:0] occupied_rows;
    wire [255:0] sample_counts;
    wire topology_valid,m_valid;
    wire [EPOCH_W-1:0] m_epoch;
    wire [15:0] m_tag;
    wire [STAGES-1:0] m_present;
    wire [63:0] m_closed_tick,m_span,m_stage_sum,m_seam_sum,m_peak_ticks;
    wire [STAGE_W-1:0] m_peak_stage;
    wire [STAGES*64-1:0] m_starts,m_stops,m_stage_ticks;
    wire [(STAGES-1)*64-1:0] m_seams;
    wire [STAGES-2:0] m_seams_present;
    wire [7:0] report_class=sample_data[316:309];
    wire [15:0] report_tag=sample_data[308:293];
    logic [2:0] sampled_status=0;
    always @(posedge clk)
        sampled_status<=rst || !sample_valid ? '0 : sample_status;
    wire [RESULT_W-1:0] result={m_status,m_epoch,m_tag,m_present,m_closed_tick,m_span,m_stage_sum,
        m_seam_sum,m_peak_ticks,m_peak_stage,m_starts,m_stops,m_stage_ticks,m_seams,m_seams_present};
    latency_operation_attribution #(
        .STAGES(STAGES),.ROWS(ROWS),.EPOCH_W(EPOCH_W),
        .WINDOW_TICKS(64'd24),.HISTORY_TICKS(64'd10),.MAX_SEAM_TICKS(64'd8)
    ) dut (.*);

    initial begin
        string vectors,wave;
        integer fd,fields,edges,completed,result_count,held_count;
        logic [2:0] want_status;
        logic [OCC_W-1:0] want_occupied;
        logic [255:0] want_counts;
        logic want_valid,held;
        logic [RESULT_W-1:0] want_result,prev_result;
        if(!$value$plusargs("vectors=%s",vectors)) $fatal(1,"missing attribution vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_latency_operation_attribution);
        end
        fd=$fopen(vectors,"r");
        if(!fd) $fatal(1,"could not open attribution vectors");
        {edges,completed,result_count,held_count,held}='0;
        @(negedge clk);
        fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h",
                       rst,now_tick,active,active_epoch,sample_valid,sample_epoch,sample_data,m_ready,
                       want_status,want_occupied,want_counts,want_valid,want_result);
        while(fields==13) begin
            @(posedge clk);
            if(!topology_valid || m_valid!==want_valid || (m_valid && result!==want_result) ||
               (!rst && {sample_status,occupied_rows,sample_counts}!=={want_status,want_occupied,want_counts}))
                $fatal(1,"attribution cycle=%0d sample=%0d/%0d out=%b/%b status=%d occupancy=%0d/%0d actual=%h expected=%h",
                       edges,sample_status,want_status,m_valid,want_valid,m_status,occupied_rows,want_occupied,result,want_result);
            if(!rst && held && (!m_valid || result!==prev_result))
                $fatal(1,"held operation result changed");
            held=m_valid && !m_ready;
            prev_result=result;
            held_count+=int'(held);
            result_count+=int'(m_valid && m_ready);
            completed+=int'(m_valid && m_ready && m_status==0);
            edges++;
            @(negedge clk);
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h",
                           rst,now_tick,active,active_epoch,sample_valid,sample_epoch,sample_data,m_ready,
                           want_status,want_occupied,want_counts,want_valid,want_result);
        end
        if(fields>0 || !$feof(fd) || !completed || !held_count)
            $fatal(1,"incomplete attribution exercise");
        $display("PASS operation stages=%0d rows=%0d edges=%0d complete=%0d reports=%0d held=%0d",
                 STAGES,ROWS,edges,completed,result_count,held_count);
        $fclose(fd);
        $finish;
    end
endmodule

`default_nettype wire
