`timescale 1ns/1ps
`default_nettype none

module tb_native_drop_copy_settlement;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic primary_valid=0,copy_valid=0,epoch_valid=0;
    wire primary_ready,copy_ready,epoch_ready;
    logic [73:0] input_key;
    logic [88:0] input_payload;
    wire native_valid,native_ready;
    wire [3:0] native_status,native_diff;
    wire [1:0] native_source;
    wire [73:0] native_key;
    wire [88:0] native_expected,native_observed;

    drop_copy_reconciliation #(.SETS(4),.WAIT_CYCLES(64),.HISTORY_CYCLES(64)) reconciler (
        .clk,.rst,.s_primary_valid(primary_valid),.s_primary_ready(primary_ready),
        .s_primary_key(input_key),.s_primary_payload(input_payload),.s_copy_valid(copy_valid),
        .s_copy_ready(copy_ready),.s_copy_key(input_key),.s_copy_payload(input_payload),
        .s_epoch_valid(epoch_valid),.s_epoch_ready(epoch_ready),.s_new_epoch(16'd9),
        .m_valid(native_valid),.m_ready(native_ready),.m_status(native_status),.m_source(native_source),
        .m_key(native_key),.m_expected(native_expected),.m_observed(native_observed),.m_diff(native_diff)
    );

    logic m_ready=0;
    wire m_valid;
    wire [3:0] m_outcome;
    wire [73:0] m_key;
    wire [15:0] m_epoch;
    wire [1:0] m_state;
    wire signed [28:0] m_position;
    wire signed [60:0] m_cash;
    wire [3:0] m_open,occupancy;
    drop_copy_settlement #(.NAMESPACES(1),.SLOTS(8)) dut (
        .clk,.rst,.s_valid(native_valid),.s_ready(native_ready),.s_namespace(1'b0),
        .s_status(native_status),.s_source(native_source),.s_key(native_key),
        .s_expected(native_expected),.s_observed(native_observed),.s_diff(native_diff),
        .m_valid,.m_ready,.m_outcome,.m_key,.m_epoch,.m_state,.m_position,.m_cash,.m_open,
        .occupied_count(occupancy)
    );

    task automatic pair(input logic [15:0] epoch,input logic [31:0] identity,input logic bust,
                        input logic [23:0] quantity,input logic [31:0] price,input logic sale);
        @(negedge clk);
        input_key={epoch,8'h35,16'd7,identity,1'b0,bust};
        input_payload={32'd444,quantity,price,sale};
        primary_valid=1;
        do @(posedge clk); while (!primary_ready);
        @(negedge clk);
        primary_valid=0;
        repeat(3) @(negedge clk);
        copy_valid=1;
        do @(posedge clk); while (!copy_ready);
        @(negedge clk);
        copy_valid=0;
    endtask

    task automatic read_book(input logic [3:0] status,input logic [15:0] epoch,input logic [1:0] state,
                             input logic signed [28:0] pos,input logic signed [60:0] cost,
                             input logic [3:0] opened);
        while (!m_valid) @(negedge clk);
        repeat(4) begin
            if (!m_valid || {m_outcome,m_epoch,m_state,m_position,m_cash,m_open} !==
                {status,epoch,state,pos,cost,opened})
                $fatal(1,"native settlement mismatch, status=%0d pos=%0d cash=%0d",m_outcome,m_position,m_cash);
            @(negedge clk);
        end
        m_ready=1;
        @(negedge clk);
        m_ready=0;
    endtask

    string trace;
    initial begin
        if ($value$plusargs("wave=%s",trace)) begin
            $dumpfile(trace);
            $dumpvars(0,tb_native_drop_copy_settlement);
        end
        repeat(3) @(negedge clk);
        rst=0;
        pair(0,32'd9,0,24'd4,32'd7,0);
        read_book(0,0,1,4,28,1);
        @(negedge clk);
        epoch_valid=1;
        do @(posedge clk); while (!epoch_ready);
        @(negedge clk);
        epoch_valid=0;
        read_book(9,9,0,4,28,1);
        pair(9,32'd9,0,24'd4,32'd7,0);
        read_book(4,9,1,4,28,1);
        pair(9,32'd9,1,24'd4,32'd7,0);
        read_book(1,9,3,0,0,0);
        pair(9,32'd17,1,24'd6,32'd19,1);
        read_book(2,9,2,0,0,0);
        pair(9,32'd17,0,24'd6,32'd19,1);
        read_book(3,9,3,0,0,0);
        if (occupancy!=2) $fatal(1,"native execution fingerprints were duplicated or released");
        $display("PASS native drop copy nets fills and busts once through epoch restart");
        $finish;
    end
    initial begin
        #20000;
        $fatal(1,"native settlement fixture timed out");
    end
endmodule

`default_nettype wire
