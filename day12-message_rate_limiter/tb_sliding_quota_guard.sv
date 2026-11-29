`timescale 1ns/1ps
`default_nettype none

module tb_sliding_quota_guard #(
    parameter integer SESSIONS = 5,
    parameter integer COST_W = 12,
    parameter integer TICK_W = 40,
    parameter integer HISTORY_LOG = 3
);
    localparam integer EPOCH_W = 5;
    localparam integer KEY_W = $clog2(SESSIONS+1);
    localparam integer LEN_W = HISTORY_LOG+1;
    localparam integer SUM_W = COST_W+LEN_W;
    localparam integer CFG_W = 3+KEY_W+LEN_W+COST_W+EPOCH_W;
    localparam integer REQUEST_W = 1+KEY_W+TICK_W+COST_W+16;
    localparam integer RESPONSE_W = 23+KEY_W+2*TICK_W+EPOCH_W+2*SUM_W;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst = 1;
    logic cfg_valid = 0,cfg_private,cfg_enable,cfg_m_ready = 0;
    logic [KEY_W-1:0] cfg_session;
    logic [LEN_W-1:0] cfg_window;
    logic [COST_W-1:0] cfg_limit;
    logic [EPOCH_W-1:0] cfg_expected_epoch;
    wire cfg_ready,cfg_m_valid;
    wire [EPOCH_W-1:0] active_epoch,cfg_m_epoch;
    wire [1:0] cfg_m_status;

    logic s_valid = 0,m_ready = 0;
    logic [KEY_W-1:0] s_session;
    logic [TICK_W-1:0] s_tick;
    logic [COST_W-1:0] s_cost;
    logic [15:0] s_tag;
    wire s_ready,m_valid,m_retry_valid;
    wire [2:0] m_status;
    wire [KEY_W-1:0] m_session;
    wire [15:0] m_tag;
    wire [TICK_W-1:0] m_tick,m_retry_tick;
    wire [EPOCH_W-1:0] m_epoch;
    wire [SUM_W-1:0] m_port_usage,m_session_usage;
    wire [1:0] m_blocked;
    sliding_quota_guard #(.SESSIONS(SESSIONS),.COST_W(COST_W),.TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG),.EPOCH_W(EPOCH_W)) dut (.*);

    logic [CFG_W-1:0] config_word;
    logic [REQUEST_W-1:0] query_word;
    logic expected_s_ready,expected_cfg_ready;
    logic [EPOCH_W-1:0] expected_epoch;
    logic [EPOCH_W+2:0] expected_cfg_result;
    logic [RESPONSE_W-1:0] expected_result;
    wire [EPOCH_W+2:0] cfg_result = cfg_m_valid ? {cfg_m_valid,cfg_m_status,cfg_m_epoch} : '0;
    wire [RESPONSE_W-1:0] result = m_valid ? {m_valid,m_status,m_session,m_tag,m_tick,m_epoch,
                            m_port_usage,m_session_usage,m_blocked,m_retry_valid,m_retry_tick} : '0;
    logic held = 0,cfg_held = 0;
    logic [RESPONSE_W-1:0] held_word;
    logic [EPOCH_W+2:0] held_config_word;
    string tape,wave;
    integer cycles = 0,replies = 0,controls = 0;

    initial begin
        integer file,scan;
        if (!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing sliding quota tape");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_sliding_quota_guard);
        end
        file = $fopen(tape,"r");
        if (!file) $fatal(1,"could not open quota trace");
        repeat(3) @(negedge clk);
        do begin
            scan = $fscanf(file,"%h %h %h %h %h %h %h %h %h %h\n",rst,m_ready,cfg_m_ready,
                           config_word,query_word,expected_cfg_ready,expected_s_ready,expected_epoch,
                           expected_cfg_result,expected_result);
            if (scan==10) begin
                {cfg_valid,cfg_private,cfg_session,cfg_enable,cfg_window,cfg_limit,cfg_expected_epoch}
                    = config_word;
                {s_valid,s_session,s_tick,s_cost,s_tag} = query_word;
                #1;
                if ({s_ready,cfg_ready} !== {expected_s_ready,expected_cfg_ready})
                    $fatal(1,"cycle %0d ready mismatch",cycles);
                if (!rst && active_epoch !== expected_epoch)
                    $fatal(1,"cycle %0d epoch %0d expected %0d",cycles,active_epoch,expected_epoch);
                if (cfg_result !== expected_cfg_result || result !== expected_result)
                    $fatal(1,"cycle %0d replies cfg %h vs %h, data %h vs %h",
                           cycles,cfg_result,expected_cfg_result,result,expected_result);
                if (!rst && held && result !== held_word)
                    $fatal(1,"held quota result changed");
                if (!rst && cfg_held && cfg_result !== held_config_word)
                    $fatal(1,"held configuration result changed");
                held = m_valid && !m_ready;
                cfg_held = cfg_m_valid && !cfg_m_ready;
                held_word = result;
                held_config_word = cfg_result;
                replies = replies+int'(m_valid && m_ready);
                controls = controls+int'(cfg_m_valid && cfg_m_ready);
                cycles = cycles+1;
                @(negedge clk);
            end
        end while(scan==10);
        if (scan!=-1 || cycles<1000 || !replies || !controls)
            $fatal(1,"incomplete or malformed quota comparison");
        $display("PASS rolling quota %0d sessions %0d cycles %0d admission replies %0d configuration replies",
                 SESSIONS,cycles,replies,controls);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"quota bench timed out");
    end
endmodule

`default_nettype wire
