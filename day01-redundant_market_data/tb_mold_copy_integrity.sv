`timescale 1ns/1ps
`default_nettype none

module tb_mold_copy_integrity #(
    parameter integer MESSAGE_BYTES=16, WINDOW=4, RETIRED=3,
    parameter integer EPOCH_W=3, TICK_W=9, EVIDENCE_DEPTH=3
);
    localparam integer OFFSET_W=$clog2(MESSAGE_BYTES+1);
    localparam integer EVIDENCE_W=EPOCH_W+156+2*TICK_W+2*OFFSET_W;
    logic clk=0, rst=1, clear_context;
    always #5 clk=~clk;
    logic [EPOCH_W-1:0] epoch;
    logic [63:0] expected_sequence, observe_sequence;
    logic [1:0] stimulus_kind, observe_source;
    wire observe_store=stimulus_kind==1, observe_duplicate=stimulus_kind==2, observe_stale=stimulus_kind==3;
    logic [15:0] observe_length;
    logic [8*MESSAGE_BYTES-1:0] observe_body;
    logic evidence_ready;
    wire evidence_valid;
    wire [EVIDENCE_W-1:0] evidence_data;
    logic [3:0] stats_index;
    wire [31:0] stats_data;
    wire suspect;
    mold_copy_integrity #(.MESSAGE_BYTES(MESSAGE_BYTES),.WINDOW(WINDOW),.RETIRED(RETIRED),
        .EPOCH_W(EPOCH_W),.TICK_W(TICK_W),.EVIDENCE_DEPTH(EVIDENCE_DEPTH)) dut (.*);

    string path;
    integer stream, fields, cycles=0, comparisons=0, offers=0, holds=0, lost=0;
    logic expected_valid, expected_suspect;
    logic [EVIDENCE_W-1:0] expected_data;
    logic [31:0] expected_stat;
    initial begin
        if (!$value$plusargs("vectors=%s",path)) $fatal(1,"missing vectors");
        stream=$fopen(path,"r");
        if (stream==0) $fatal(1,"cannot open %s",path);
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(stream)) begin
            fields=$fscanf(stream,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",epoch,
               expected_sequence,clear_context,stimulus_kind,observe_source,observe_sequence,
               observe_length,observe_body,evidence_ready,stats_index,
               expected_valid,expected_data,expected_stat,expected_suspect);
            if (fields!=14) $fatal(1,"invalid input at clock %0d",cycles);
            @(posedge clk);
            if ({evidence_valid,evidence_data,stats_data,suspect} !==
                {expected_valid,expected_data,expected_stat,expected_suspect})
                $fatal(1,"clock %0d stat index %0d actual=%h/%h/%h/%h expected=%h/%h/%h/%h",cycles,
                       stats_index,evidence_valid,evidence_data,stats_data,suspect,expected_valid,
                       expected_data,expected_stat,expected_suspect);
            cycles++;
            comparisons += observe_duplicate || observe_stale;
            offers += evidence_valid && evidence_ready;
            holds += evidence_valid && !evidence_ready;
            if (stats_index==11 && stats_data!=0) lost++;
            @(negedge clk);
        end
        if (holds==0 || lost==0 || comparisons==0) $fatal(1,"missing backpressure coverage");
        $display("PASS copy integrity: %0d exact clocks, %0d comparisons, %0d reports, %0d output holds",
                 cycles,comparisons,offers,holds);
        $finish;
    end
endmodule

`default_nettype wire
