`timescale 1ns/1ps
`default_nettype none

module tb_risk_drawdown_link;
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1,guard_cfg=0,mark_valid=0;
    wire guard_ready,guard_ack,mark_ready,mark_ack;
    wire [3:0] guard_status,mark_status;
    wire [3:0] guard_generation;
    wire [10:0] measured_loss;
    wire trip_accounts;
    wire halt_request,halted;
    logic [7:0] now_tick=16;

    risk_drawdown_guard #(.ACCOUNTS(1),.MARK_W(11),.TICK_W(8),.SEQ_W(5),.GEN_W(4)) guard (
        .clk,.rst,.now_tick,.halt_request,.trip_accounts,
        .cfg_valid(guard_cfg),.cfg_ready(guard_ready),.cfg_op(2'd0),.cfg_account(1'b0),
        .cfg_tag(16'd9),.cfg_generation(4'd0),.cfg_loss_limit(11'd25),
        .cfg_age_limit(8'd10),.cfg_initial_tick(8'd16),.cfg_initial_sequence(5'd4),.cfg_initial_mark(11'sd20),
        .cfg_m_valid(guard_ack),.cfg_m_ready(1'b1),.cfg_m_status(guard_status),.cfg_m_generation(guard_generation),
        .mark_valid,.mark_ready,.mark_account(1'b0),.mark_tag(16'h44),.mark_generation(4'd1),
        .mark_tick(now_tick),.mark_sequence(5'd5),.mark_value(-11'sd5),
        .mark_m_valid(mark_ack),.mark_m_ready(1'b1),.mark_m_status(mark_status),.mark_m_drawdown(measured_loss)
    );

    logic cfg_valid=0;
    wire cfg_ready;
    logic s_valid=0;
    wire s_ready;
    logic [2:0] s_op=0;
    logic [15:0] s_tag=0;
    logic s_slot=0;
    logic [2:0] s_generation=0,s_event_seq=0;
    logic [7:0] s_price=0,s_qty=0;
    wire m_valid,m_slot_live;
    logic m_ready=0;
    wire [4:0] m_code;
    wire [15:0] m_tag,m_executed_notional,m_open_notional;
    wire [7:0] m_leaves;
    wire [1:0] m_open_orders;
    wire [2:0] m_generation;
    hft_order_risk_gateway #(.NUM_ACCOUNTS(1),.NUM_INSTRUMENTS(1),.ORDER_SLOTS(2),
        .PRICE_W(8),.QTY_W(8),.GEN_W(3),.EVENT_W(3)) gateway (
        .clk,.rst,.halt_req(halt_request),.halted,.cfg_valid,.cfg_ready,.cfg_account(1'b0),
        .cfg_instrument(1'b0),.cfg_sell(1'b0),.cfg_enable(1'b1),
        .cfg_min_price(8'd1),.cfg_max_price(8'd100),.cfg_max_order_qty(8'd12),
        .cfg_max_open_notional(16'd2000),.cfg_max_open_orders(2'd2),
        .s_valid,.s_ready,.s_op,.s_tag,.s_account(1'b0),.s_instrument(1'b0),
        .s_sell(1'b0),.s_slot,.s_generation,.s_event_seq,.s_price,.s_qty,
        .m_valid,.m_ready,.m_code,.m_slot_live,.m_tag,.m_leaves,.m_generation,
        .m_executed_notional,.m_open_notional,.m_open_orders
    );

    integer clocks=0;
    always @(posedge clk) begin
        clocks+=1;
        if (clocks>200)
            $fatal(1,"timeout waiting for the linked drawdown/native reply");
        if (!rst && mark_ack && {mark_status,measured_loss}!={4'd9,11'd25})
            $fatal(1,"guard must retain an exact inclusive loss of 25");
    end

    task automatic submit_order(
        input [2:0] op,input bit slot,input [15:0] tag,input [2:0] generation,seq,
        input [7:0] price,quantity
    );
        begin
            {s_valid,s_op,s_slot,s_tag,s_generation,s_event_seq,s_price,s_qty} =
                {1'b1,op,slot,tag,generation,seq,price,quantity};
            @(posedge clk);
            while (!s_ready) @(posedge clk);
            @(negedge clk);
            s_valid=0;
        end
    endtask

    task automatic expect_order(
        input [15:0] tag,input [4:0] code,input bit live,input [7:0] leaves,
        input [15:0] open_value,executed,input [1:0] count
    );
        begin
            @(posedge clk);
            while (!m_valid) @(posedge clk);
            repeat (3) begin
                if ({m_valid,m_tag,m_code,m_slot_live,m_leaves,m_open_notional,m_executed_notional,m_open_orders}!==
                    {1'b1,tag,code,live,leaves,open_value,executed,count})
                    $fatal(1,"native order tag=%0d status=%0d leaves=%0d reservations=%0d execution=%0d",
                        m_tag,m_code,m_leaves,m_open_notional,m_executed_notional);
                @(posedge clk);
            end
            @(negedge clk);
            m_ready=1;
            @(negedge clk);
            m_ready=0;
        end
    endtask

    string waves;
    initial begin
        if ($value$plusargs("wave=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(1,tb_risk_drawdown_link);
        end
        repeat (3) @(negedge clk);
        rst=0;
        guard_cfg=1;
        cfg_valid=1;
        @(posedge clk);
        if (!(cfg_ready && guard_ready)) $fatal(1,"initial policies must install independently");
        @(negedge clk);
        {cfg_valid,guard_cfg}=0;
        @(posedge clk);
        if ({guard_ack,guard_status,guard_generation}!={1'b1,4'd0,4'd1} || halted)
            $fatal(1,"a fresh guarded baseline must permit the native gateway");
        @(negedge clk);
        submit_order(0,0,16'h11,0,0,20,7);
        expect_order(16'h11,0,1,7,140,0,1);
        if (m_generation!=1) $fatal(1,"expected authoritative native slot generation");
        submit_order(0,1,16'h12,0,0,30,5);

        // The existing native pipeline commits three rising edges after
        // intake. Present the adverse mark just before that exact edge.
        repeat (2) @(posedge clk);
        @(negedge clk);
        now_tick=17;
        mark_valid=1;
        #1;
        if (!halt_request || trip_accounts || !mark_ready)
            $fatal(1,"same-edge risk halt must precede the registered trip");
        @(posedge clk);
        @(negedge clk);
        mark_valid=0;
        expect_order(16'h12,19,0,0,140,0,1);
        if (!halted || !trip_accounts)
            $fatal(1,"latch the native halt after the violating mark");

        submit_order(1,0,16'h13,1,1,19,3);
        expect_order(16'h13,0,1,4,80,57,1);
        submit_order(2,0,16'h14,1,2,0,0);
        expect_order(16'h14,0,0,0,0,57,0);
        $display("PASS native drawdown link: exact commit halt, retained reserve, fill and cancel reconciliation");
        $finish;
    end
endmodule

`default_nettype wire
