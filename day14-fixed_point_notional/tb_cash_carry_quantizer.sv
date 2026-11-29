`timescale 1ns/1ps

module tb_cash_carry_quantizer #(
    parameter integer ACCOUNTS = 3,
    parameter integer RAW_W = 16,
    parameter integer FRACTION_BITS = 3,
    parameter integer EPOCH_W = 5,
    parameter integer SEQ_W = 6,
    parameter integer TAG_W = 12
);
    localparam integer ACCOUNT_W = $clog2(ACCOUNTS+1);
    localparam integer RES_W = FRACTION_BITS+1;
    localparam integer DELTA_W = RAW_W-FRACTION_BITS+1;
    localparam integer REQUEST_W = 3+ACCOUNT_W+EPOCH_W+SEQ_W+TAG_W+RAW_W+RES_W+1;
    localparam integer REPLY_W = 3+4+ACCOUNT_W+TAG_W+EPOCH_W+SEQ_W+3+RES_W+DELTA_W;
    bit clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic s_valid,m_ready;
    wire s_ready,m_valid;
    logic [2:0] s_op;
    logic [ACCOUNT_W-1:0] s_account;
    logic [EPOCH_W-1:0] s_epoch;
    logic [SEQ_W-1:0] s_sequence;
    logic [TAG_W-1:0] s_tag;
    logic signed [RAW_W-1:0] s_raw;
    logic signed [RES_W-1:0] s_seed_residual;
    logic s_seed_parity;
    wire [2:0] m_op;
    wire [3:0] m_status;
    wire [ACCOUNT_W-1:0] m_account;
    wire [TAG_W-1:0] m_tag;
    wire [EPOCH_W-1:0] m_epoch;
    wire [SEQ_W-1:0] m_next_sequence;
    wire m_active,m_exhausted,m_parity;
    wire signed [RES_W-1:0] m_residual;
    wire signed [DELTA_W-1:0] m_delta;

    cash_carry_quantizer #(.ACCOUNTS(ACCOUNTS),.RAW_W(RAW_W),.FRACTION_BITS(FRACTION_BITS),
        .EPOCH_W(EPOCH_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W)) dut (.*);
    wire [REPLY_W-1:0] reply = {m_op,m_status,m_account,m_tag,m_epoch,m_next_sequence,
        m_active,m_exhausted,m_parity,m_residual,m_delta};
    wire [REPLY_W+1:0] observed = {s_ready,m_valid,m_valid ? reply : REPLY_W'(0)};

    task automatic input_row(input integer fd,output integer read_count,output logic [REPLY_W+1:0] wanted);
        logic [REQUEST_W-1:0] request;
        read_count = $fscanf(fd,"%h %h %h %h %h",rst,s_valid,m_ready,request,wanted);
        {s_op,s_account,s_epoch,s_sequence,s_tag,s_raw,s_seed_residual,s_seed_parity} = request;
    endtask

    initial begin
        string filename,wave;
        integer stimulus,columns,edges;
        logic [REPLY_W+1:0] reference;
        if (!$value$plusargs("vectors=%s",filename)) $fatal(1,"supply a cash carry vector file");
        stimulus = $fopen(filename,"r");
        if (!stimulus) $fatal(1,"could not open cash carry vectors");
        if ($value$plusargs("waves=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_cash_carry_quantizer);
        end
        repeat (3) @(negedge clk);
        edges = 0;
        input_row(stimulus,columns,reference);
        while (columns == 5) begin
            #1;
            if (observed !== reference)
                $fatal(1,"cash carry profile slots=%0d Q%0d edge %0d got %h expected %h",
                       ACCOUNTS,FRACTION_BITS,edges,observed,reference);
            @(negedge clk);
            edges++;
            input_row(stimulus,columns,reference);
        end
        if (columns > 0 || !$feof(stimulus)) $fatal(1,"unrecognized cash carry vector tail");
        $fclose(stimulus);
        $display("PASS fractional cash carry: %0d accounts, Q%0d, %0d independent clock checks",
                 ACCOUNTS,FRACTION_BITS,edges);
        $finish;
    end
endmodule
