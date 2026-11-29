`timescale 1ns/1ps
`default_nettype none

module tb_drop_copy_settlement #(
    parameter integer NAMESPACES=3,SLOTS=6
);
    localparam integer NS_W=$clog2(NAMESPACES+1),COUNT_W=$clog2(SLOTS+1);
    localparam integer POS_W=25+COUNT_W,CASH_W=57+COUNT_W;
    localparam integer INPUT_W=263+NS_W,OUTPUT_W=97+NS_W+POS_W+CASH_W+COUNT_W;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic s_valid=0,m_ready=0;
    logic [NS_W-1:0] s_namespace;
    logic [3:0] s_status,s_diff;
    logic [1:0] s_source;
    logic [73:0] s_key;
    logic [88:0] s_expected,s_observed;
    wire s_ready,m_valid;
    wire [3:0] m_outcome;
    wire [NS_W-1:0] m_namespace;
    wire [73:0] m_key;
    wire [15:0] m_epoch;
    wire [1:0] m_state;
    wire signed [POS_W-1:0] m_position;
    wire signed [CASH_W-1:0] m_cash;
    wire [COUNT_W-1:0] m_open,occupied_count;
    wire [NAMESPACES*POS_W-1:0] position;
    wire [NAMESPACES*CASH_W-1:0] cash;
    wire [NAMESPACES*COUNT_W-1:0] open_count;
    wire [NAMESPACES*16-1:0] active_epochs;
    drop_copy_settlement #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS)) dut (.*);

    logic expect_ready,held=0;
    logic [INPUT_W-1:0] input_word;
    logic [OUTPUT_W-1:0] expect_result,held_word;
    logic [NAMESPACES*POS_W-1:0] expect_position;
    logic [NAMESPACES*CASH_W-1:0] expect_cash;
    logic [NAMESPACES*COUNT_W-1:0] expect_open;
    logic [NAMESPACES*16-1:0] expect_epoch;
    logic [COUNT_W-1:0] expect_occupied;
    wire [OUTPUT_W-1:0] result=m_valid ? {m_valid,m_outcome,m_namespace,m_key,m_epoch,m_state,
                                          m_position,m_cash,m_open} : '0;
    integer clocks=0,receipts=0;
    string tape;

    initial begin
        integer fd,rc;
        if (!$value$plusargs("tape=%s",tape)) $fatal(1,"missing settlement tape");
        fd=$fopen(tape,"r");
        if (!fd) $fatal(1,"unable to read settlement tape");
        repeat(3) @(negedge clk);
        do begin
            rc=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h\n",rst,m_ready,input_word,expect_ready,
                expect_result,expect_position,expect_cash,expect_open,expect_epoch,expect_occupied);
            if (rc==10) begin
                {s_valid,s_namespace,s_status,s_source,s_key,s_expected,s_observed,s_diff}=input_word;
                #1;
                if ({s_ready,result} !== {expect_ready,expect_result})
                    $fatal(1,"settlement receipt mismatch at cycle=%0d got %h vs %h",
                        clocks,result,expect_result);
                if (!rst && {position,cash,open_count,active_epochs,occupied_count} !==
                    {expect_position,expect_cash,expect_open,expect_epoch,expect_occupied})
                    $fatal(1,"namespace balance, epoch or occupancy mismatch at %0d",clocks);
                if (!rst && held && result!==held_word)
                    $fatal(1,"settlement receipt changed while held");
                held=m_valid && !m_ready;
                held_word=result;
                clocks=clocks+1;
                receipts=receipts+int'(m_valid && m_ready);
                @(negedge clk);
            end
        end while(rc==10);
        if (rc!=-1 || !receipts) $fatal(1,"bad or incomplete settlement stimulus");
        $display("PASS settlement %0d namespaces %0d slots at %0d edges %0d receipts",
                 NAMESPACES,SLOTS,clocks,receipts);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"settlement checker timed out");
    end
endmodule

`default_nettype wire
