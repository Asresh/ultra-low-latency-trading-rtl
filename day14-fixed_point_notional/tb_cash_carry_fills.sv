`timescale 1ns/1ps
`include "cash_carry_codes.svh"

// Compare the native per-fill notional interface against cumulative cash
// settlement starting from the same unrounded price/quantity product.
module tb_cash_carry_fills;
    bit clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic s_valid = 0, m_ready = 0;
    wire s_ready,m_valid;
    logic [2:0] s_op;
    logic [7:0] s_sequence = 0;
    wire signed [63:0] s_raw;
    wire [3:0] m_status;
    wire signed [61:0] m_delta;
    wire signed [3:0] m_residual;
    wire m_parity;
    logic native_valid = 0, native_ready = 0, sell = 0;
    wire native_take,native_reply,native_sell;
    logic [31:0] numerator_price = 0, quantity = 0;
    wire [63:0] unsigned_product = 64'(numerator_price)*64'(quantity);
    wire [63:0] gross,fee,cash;
    wire [2:0] native_status;
    integer paid = 0, separate = 0, observed = 0, held_cycles = 0;
    assign s_raw = s_op == `CARRY_POST ? (sell ? -$signed(unsigned_product) : $signed(unsigned_product)) : 64'sd0;

    cash_carry_quantizer #(.ACCOUNTS(1),.FRACTION_BITS(3),.EPOCH_W(4),.SEQ_W(8),.TAG_W(8)) ledger (
        .clk,.rst,.s_valid,.s_ready,.s_op,.s_account(1'b0),.s_epoch(4'd1),.s_sequence,.s_tag(s_sequence),
        .s_raw,.s_seed_residual(4'd0),.s_seed_parity(1'b0),.m_valid,.m_ready,
        .m_op(),.m_status,.m_account(),.m_tag(),.m_epoch(),.m_next_sequence(),.m_active(),
        .m_exhausted(),.m_parity,.m_residual,.m_delta
    );
    fixed_point_notional #(.PRICE_FRAC(3)) legacy (
        .clk,.rst,.req_valid(native_valid),.req_ready(native_take),.req_tag({8'd0,s_sequence}),
        .req_price(numerator_price),.req_qty(quantity),.req_fee_bps(16'd0),.req_round(2'd2),.req_sell(sell),
        .req_limit_en(1'b0),.req_limit(64'd0),.rsp_valid(native_reply),.rsp_ready(native_ready),
        .rsp_tag(),.rsp_status(native_status),.rsp_sell(native_sell),.rsp_gross(gross),.rsp_fee(fee),
        .rsp_cash(cash),.rsp_inexact()
    );

    task automatic fill(input integer price_value, size, input bit side,
                        input integer expected_delta, expected_residual, expected_independent);
        logic [66:0] probe;
        @(negedge clk);
        numerator_price = 32'(price_value);
        quantity = 32'(size);
        sell = side;
        s_op = `CARRY_POST;
        s_valid = 1;
        native_valid = 1;
        @(posedge clk);
        if (!native_take || !s_ready)
            $fatal(1,"notional and carry endpoints are not ready together");
        @(negedge clk);
        s_valid = 0;
        native_valid = 0;
        if (!m_valid || m_status != `CARRY_OK || int'(m_delta) != expected_delta ||
            int'(m_residual) != expected_residual)
            $fatal(1,"unexpected whole-unit carry settlement on fill %0d",s_sequence);
        probe = {m_parity,m_residual,m_delta};
        while (!native_reply) begin
            @(negedge clk);
            held_cycles++;
            if (!m_valid || {m_parity,m_residual,m_delta} !== probe)
                $fatal(1,"carry output changed while the native fill partner completed");
        end
        if (native_status != 0 || fee != 0 || cash != abs_value(expected_independent) ||
            gross != cash || native_sell != side)
            $fatal(1,"legacy per-fill rounding disagrees with the same market fill");
        paid += int'(m_delta);
        separate += expected_independent;
        observed++;
        m_ready = 1;
        native_ready = 1;
        @(negedge clk);
        m_ready = 0;
        native_ready = 0;
        s_sequence++;
    endtask

    function automatic logic [63:0] abs_value(input integer value);
        abs_value = 64'(value < 0 ? -value : value);
    endfunction

    initial begin
        repeat (4) @(negedge clk);
        rst = 0;
        s_op = `CARRY_OPEN;
        s_valid = 1;
        @(negedge clk);
        s_valid = 0;
        if (!m_valid || m_status != 0)
            $fatal(1,"could not open carry account");
        m_ready = 1;
        @(negedge clk);
        m_ready = 0;

        fill(4,1,0, 0, 4,0);
        fill(4,1,0, 1, 0,0);
        fill(4,1,0, 1,-4,0);
        fill(4,1,1,-1, 0,0);
        fill(4,1,1,-1, 4,0);
        fill(4,1,1, 0, 0,0);
        fill(4,1,1, 0,-4,0);
        fill(4,1,1,-1, 0,0);
        fill(5,3,0, 2,-1,2);
        if (paid != 1 || separate != 2)
            $fatal(1,"native fill comparison lost its cumulative conservation");
        $display("PASS native fill link: %0d shared fills, cumulative %0d, per-fill %0d, %0d held cycles",
                 observed,paid,separate,held_cycles);
        $finish;
    end
    initial begin #100000; $fatal(1,"native fill link timed out"); end
endmodule
