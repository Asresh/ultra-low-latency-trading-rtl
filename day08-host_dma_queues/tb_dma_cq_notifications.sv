`timescale 1ns/1ps

module tb_dma_cq_notifications #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer AGE_W = 8,
    parameter integer EPOCH_W = 5
);
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1;
    localparam integer COUNT_W = RING_LOG+1;
    localparam integer PAYLOAD_W = BANK_W+EPOCH_W+16+3+96+3*COUNT_W+AGE_W;
    localparam integer SAMPLE_W = 3+PAYLOAD_W+BANKS*(EPOCH_W+2);
    bit clk = 0, reset = 1;
    always #5 clk = ~clk;
    logic [BANKS-1:0] native_enabled,epoch_step,configuring;
    logic [BANKS-1:0][31:0] native_head,native_tail;
    logic note_cfg_valid,note_ready;
    logic [BANK_W-1:0] note_cfg_bank;
    logic [1:0] note_cfg_mode;
    logic [COUNT_W-1:0] note_cfg_min,note_cfg_max;
    logic [AGE_W-1:0] note_cfg_delay;
    logic [15:0] note_cfg_vector;
    wire note_cfg_ready,note_cfg_error,note_valid;
    wire [BANK_W-1:0] note_bank;
    wire [EPOCH_W-1:0] note_epoch;
    wire [15:0] note_vector;
    wire [2:0] note_reason;
    wire [31:0] note_head,note_first,note_tail;
    wire [COUNT_W-1:0] note_count,note_unreturned,note_threshold;
    wire [AGE_W-1:0] note_age;
    wire [BANKS-1:0][EPOCH_W-1:0] current_epoch;
    wire [BANKS-1:0] epoch_exhausted,cursor_fault;

    dma_cq_notifications #(.BANKS(BANKS),.RING_LOG(RING_LOG),.AGE_W(AGE_W),.EPOCH_W(EPOCH_W)) dut (.*);
    wire [PAYLOAD_W-1:0] payload = {note_bank,note_epoch,note_vector,note_reason,note_head,note_first,
                                  note_tail,note_count,note_unreturned,note_age,note_threshold};
    wire [SAMPLE_W-1:0] observed = {note_cfg_ready,note_cfg_error,note_valid,
        note_valid ? payload : PAYLOAD_W'(0),current_epoch,epoch_exhausted,cursor_fault};

    task automatic read_inputs(input integer fd,output integer columns);
        columns = $fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h",
            reset,native_enabled,native_head,native_tail,epoch_step,configuring,note_cfg_valid,note_cfg_bank,
            note_cfg_mode,note_cfg_min,note_cfg_max,note_cfg_delay,note_cfg_vector,note_ready);
    endtask

    initial begin
        string input_path,expected_path;
        integer stimulus,expected,columns,edges;
        logic [SAMPLE_W-1:0] reference;
        if (!$value$plusargs("input=%s",input_path) || !$value$plusargs("expected=%s",expected_path))
            $fatal(1,"pass +input and +expected");
        stimulus = $fopen(input_path,"r");
        expected = $fopen(expected_path,"r");
        if (!stimulus || !expected) $fatal(1,"failed to open notification vectors");
        repeat (3) @(negedge clk);
        edges = 0;
        read_inputs(stimulus,columns);
        while (columns == 14) begin
            #1;
            if ($fscanf(expected,"%h",reference) != 1)
                $fatal(1,"missing notification oracle data at edge %0d",edges);
            if (observed !== reference)
                $fatal(1,"notification edge %0d got %h expected %h",edges,observed,reference);
            @(negedge clk);
            edges++;
            read_inputs(stimulus,columns);
        end
        if (columns > 0 || !$feof(stimulus) || $fscanf(expected,"%h",reference) > 0)
            $fatal(1,"invalid tail in notification oracle vectors");
        $fclose(stimulus);
        $fclose(expected);
        $display("PASS CQ notification cycle oracle: %0d banks, %0d ring depth, %0d edges",BANKS,1<<RING_LOG,edges);
        $finish;
    end
endmodule
