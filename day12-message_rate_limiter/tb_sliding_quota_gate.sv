`timescale 1ns/1ps
`default_nettype none

module tb_sliding_quota_gate;
    localparam integer DATA_W=25, COST_W=5, TICK_W=8, EPOCH_W=4;
    localparam integer HISTORY_LOG=2, LEN_W=3, KEY_W=2, SUM_W=8, AUDIT_W=60;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0,cfg_private,cfg_enable=1,cfg_m_ready=1;
    logic [KEY_W-1:0] cfg_session=0;
    logic [LEN_W-1:0] cfg_window=LEN_W'(4);
    logic [COST_W-1:0] cfg_limit;
    logic [EPOCH_W-1:0] cfg_expected_epoch;
    wire cfg_ready,cfg_m_valid;
    wire [EPOCH_W-1:0] active_epoch,cfg_m_epoch;
    wire [1:0] cfg_m_status;
    logic s_valid=0,a_ready=0,tx_ready=0;
    wire s_ready,a_valid,tx_valid;
    logic [KEY_W-1:0] s_session=0;
    logic [TICK_W-1:0] s_tick;
    logic [COST_W-1:0] s_cost;
    logic [15:0] s_tag;
    logic [DATA_W-1:0] s_data;
    wire [AUDIT_W-1:0] a_data;
    wire [15:0] tx_tag;
    wire [DATA_W-1:0] tx_data;
    int audit_count=0,send_count=0;

    sliding_quota_gate #(.DATA_W(DATA_W),.SESSIONS(3),.COST_W(COST_W),.TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG),.EPOCH_W(EPOCH_W)) dut (.*);

    task automatic configure(input logic only_session, input logic [COST_W-1:0] capacity);
        @(negedge clk);
        cfg_private=only_session;
        cfg_limit=capacity;
        cfg_expected_epoch=active_epoch;
        cfg_valid=1;
        do @(posedge clk); while (!cfg_ready);
        @(negedge clk);
        if (!cfg_m_valid || cfg_m_status!=0 || cfg_m_epoch!=cfg_expected_epoch+1'b1)
            $fatal(1,"configuration did not commit");
        cfg_valid=0;
    endtask

    task automatic offer(input logic [15:0] tag, input logic [TICK_W-1:0] tick,
                         input logic [COST_W-1:0] cost);
        @(negedge clk);
        s_tag=tag;
        s_tick=tick;
        s_cost=cost;
        s_data={9'h17c,tag};
        s_valid=1;
        do @(posedge clk); while (!s_ready);
        @(negedge clk);
        s_valid=0;
        while (!a_valid) @(negedge clk);
    endtask

    task automatic take_audit(input logic [2:0] status, input logic [15:0] tag,
                              input logic [1:0] remaining_scopes, input logic [TICK_W-1:0] retry);
        if (!a_valid || a_data[AUDIT_W-1-:3]!==status ||
            a_data[AUDIT_W-4-KEY_W-:16]!==tag ||
            a_data[TICK_W+2-:2]!==remaining_scopes || !a_data[TICK_W] ||
            a_data[TICK_W-1:0]!==retry)
            $fatal(1,"audit did not identify the admission and exact retry");
        a_ready=1;
        @(negedge clk);
        a_ready=0;
    endtask

    task automatic take_payload(input logic [15:0] tag);
        if (!tx_valid || tx_tag!==tag || tx_data!=={9'h17c,tag})
            $fatal(1,"forwarded data or correlation changed");
        tx_ready=1;
        @(negedge clk);
        tx_ready=0;
    endtask

    always @(posedge clk) begin
        if (a_valid && a_ready) audit_count<=audit_count+1;
        if (tx_valid && tx_ready) send_count<=send_count+1;
    end

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        configure(0,6);
        configure(1,5);
        offer(16'h101,5,4);
        take_payload(16'h101);
        repeat(4) begin
            @(negedge clk);
            if (tx_valid || s_ready) $fatal(1,"retired TX duplicated or input replaced held audit");
        end
        take_audit(0,16'h101,0,5);
        offer(16'h102,6,2);
        if (tx_valid) $fatal(1,"private rejection forwarded a payload");
        take_audit(1,16'h102,2,9);
        offer(16'h103,9,2);
        take_audit(0,16'h103,0,9);
        repeat(4) begin
            @(negedge clk);
            if (a_valid || !tx_valid || tx_data!=={9'h17c,16'h103})
                $fatal(1,"audit repeated or held payload corrupted");
        end
        take_payload(16'h103);
        if (audit_count!=3 || send_count!=2)
            $fatal(1,"unexpected number of payload or audit transfers");
        $display("PASS sliding quota payload and audit independence");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1,"sliding quota gate timed out");
    end
endmodule

`default_nettype wire
