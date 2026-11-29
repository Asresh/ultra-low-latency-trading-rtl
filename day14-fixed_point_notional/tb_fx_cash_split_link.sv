`timescale 1ns/1ps
`default_nettype none

module tb_fx_cash_split_link;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0,commit_valid=0,fx_request=0;
    logic [1:0] currency=0;
    logic [15:0] fx_tag=0;
    wire cfg_ready,commit_ready,fx_ready,fx_valid,split_ready;
    wire [15:0] converted_tag;
    wire [2:0] fx_status;
    wire signed [64:0] converted_cash;
    wire fx_take = fx_status!=0 || split_ready;
    int rejected=0,admitted=0;

    fx_cash_converter #(.CURRENCIES(3),.ROWS(2),.RATE_W(8),.RATE_FRAC(4),.TIME_W(8)) fx (
        .clk,.rst,.tick(8'd11),.cfg_valid,.cfg_ready,.cfg_row(2'd0),.cfg_enable(1'b1),
        .cfg_from(2'd0),.cfg_to(2'd1),.cfg_bid(8'd20),.cfg_ask(8'd24),.cfg_observed_tick(8'd10),
        .commit_valid,.commit_ready,.s_valid(fx_request),.s_ready(fx_ready),.s_tag(fx_tag),
        .s_from(currency),.s_to(2'd1),.s_allow_pivot(1'b0),.s_pivot(2'd0),.s_max_age(8'd3),
        .s_amount(-65'sd13),.s_round(2'd2),.m_valid(fx_valid),.m_ready(fx_take),
        .m_tag(converted_tag),.m_status(fx_status),.m_amount(converted_cash)
    );

    logic row_valid=0,row_last=0,m_ready=0,done_ready=0;
    logic [7:0] row_beneficiary;
    logic [3:0] row_weight;
    wire row_ready,m_valid,m_last,m_rounding_unit,done_valid;
    wire [15:0] m_tag,done_tag;
    wire [1:0] m_index,done_rows,done_rounding_units;
    wire [7:0] m_beneficiary;
    wire signed [64:0] m_allocation,done_total;
    wire [2:0] done_status;
    cash_split_allocator #(.ROWS(3),.WEIGHT_W(4),.BENEFICIARY_W(8)) split (
        .clk,.rst,.begin_valid(fx_valid && fx_status==0),.begin_ready(split_ready),
        .begin_tag(converted_tag),.begin_rows(2'd3),.begin_amount(converted_cash),
        .row_valid,.row_ready,.row_tag(16'h4130),.row_beneficiary,.row_weight,.row_last,.abort_valid(1'b0),
        .m_valid,.m_ready,.m_tag,.m_index,.m_beneficiary,.m_allocation,.m_rounding_unit,.m_last,
        .done_valid,.done_ready,.done_tag,.done_status,.done_rows,.done_rounding_units,.done_total
    );

    always @(posedge clk)
        if (fx_valid && fx_take) begin
            if (fx_status==0) begin
                if (converted_cash!==-65'sd16 || converted_tag!==16'h4130)
                    $fatal(1,"directed FX snapshot did not convert the signed input");
                admitted<=admitted+1;
            end else begin
                if (fx_status!=2 || converted_tag!==16'h4131)
                    $fatal(1,"bad FX verdict for missing conversion");
                rejected<=rejected+1;
            end
        end

    task automatic offer_fx(input logic [1:0] source,input logic [15:0] tag);
        @(negedge clk);
        currency=source;
        fx_tag=tag;
        fx_request=1;
        do @(posedge clk); while (!fx_ready);
        @(negedge clk);
        fx_request=0;
    endtask

    task automatic put_row(input logic [7:0] beneficiary,input logic [3:0] wt,input logic last);
        @(negedge clk);
        {row_beneficiary,row_weight,row_last}={beneficiary,wt,last};
        row_valid=1;
        do @(posedge clk); while (!row_ready);
        @(negedge clk);
        row_valid=0;
    endtask

    task automatic check_row(input logic [1:0] pos,input logic [7:0] beneficiary,
                             input logic signed [64:0] amount,input logic bonus,input logic last);
        while (!m_valid) @(negedge clk);
        repeat(3) begin
            if ({m_tag,m_index,m_beneficiary,m_allocation,m_rounding_unit,m_last} !==
                {16'h4130,pos,beneficiary,amount,bonus,last})
                $fatal(1,"unexpected signed cash allocation at index %0d",pos);
            @(negedge clk);
        end
        m_ready=1;
        @(negedge clk);
        m_ready=0;
    endtask

    initial begin
        repeat(3) @(negedge clk);
        rst=0;
        cfg_valid=1;
        do @(posedge clk); while (!cfg_ready);
        @(negedge clk);
        cfg_valid=0;
        commit_valid=1;
        do @(posedge clk); while (!commit_ready);
        @(negedge clk);
        commit_valid=0;
        offer_fx(0,16'h4130);
        put_row(1,2,0);
        put_row(2,2,0);
        put_row(3,3,1);
        offer_fx(2,16'h4131);
        check_row(0,1,-65'sd5,1,0);
        check_row(1,2,-65'sd4,0,0);
        check_row(2,3,-65'sd7,1,1);
        if (!done_valid || {done_tag,done_status,done_rows,done_rounding_units,done_total} !==
            {16'h4130,3'd0,2'd3,2'd2,-65'sd16})
            $fatal(1,"allocation audit did not conserve the actual FX cash result");
        done_ready=1;
        @(negedge clk);
        done_ready=0;
        repeat(6) begin
            @(negedge clk);
            if (!split_ready || m_valid || done_valid) $fatal(1,"missing FX rate opened an allocation");
        end
        if (admitted!=1 || rejected!=1) $fatal(1,"FX outcomes were lost in the linked test");
        $display("PASS native FX-to-allocation cash flow: -5, -4, -7 and one fenced FX miss");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1,"native FX split link timed out");
    end
endmodule

`default_nettype wire
