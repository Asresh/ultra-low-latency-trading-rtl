`timescale 1ns/1ps
`default_nettype none

module tb_rolling_quota_scheduler #(
    parameter integer SESSIONS = 3,
    parameter integer DEPTH = 3
);
    localparam integer TICK_W=8, COST_W=5, HISTORY_LOG=3, EPOCH_W=4, DATA_W=16;
    localparam integer KEY_W=$clog2(SESSIONS+1), LEN_W=HISTORY_LOG+1,
        SUM_W=COST_W+LEN_W, COUNT_W=$clog2(DEPTH+1);

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst;
    logic [TICK_W-1:0] now_tick;
    wire time_fault;
    logic cfg_valid, cfg_private, cfg_enable, cfg_m_ready;
    wire cfg_ready, cfg_m_valid;
    logic [KEY_W-1:0] cfg_session;
    logic [LEN_W-1:0] cfg_window;
    logic [COST_W-1:0] cfg_limit;
    logic [EPOCH_W-1:0] cfg_expected_epoch;
    wire [EPOCH_W-1:0] active_epoch, cfg_m_epoch;
    wire [1:0] cfg_m_status;

    logic s_valid;
    wire s_ready, s_rejected;
    logic [KEY_W-1:0] s_session;
    logic [COST_W-1:0] s_cost;
    logic [15:0] s_tag;
    logic [DATA_W-1:0] s_data;
    logic [TICK_W-1:0] s_earliest, s_expiry;

    wire [SESSIONS-1:0] audit_valid, tx_valid, retry_pending, retry_known;
    logic [SESSIONS-1:0] audit_ready, tx_ready;
    wire [SESSIONS-1:0][2:0] audit_status;
    wire [SESSIONS-1:0][15:0] terminal_tag;
    wire [SESSIONS-1:0][EPOCH_W-1:0] terminal_epoch;
    wire [SESSIONS-1:0][TICK_W-1:0] terminal_tick, retry_tick;
    wire [SESSIONS-1:0][SUM_W-1:0] audit_port_usage, audit_session_usage;
    wire [SESSIONS-1:0][1:0] audit_blocked;
    wire [SESSIONS-1:0][7:0] audit_attempts;
    wire [SESSIONS-1:0][COUNT_W-1:0] queued;
    wire [SESSIONS-1:0][DATA_W-1:0] tx_data;

    rolling_quota_scheduler #(
        .SESSIONS(SESSIONS), .DEPTH(DEPTH), .COST_W(COST_W), .TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG), .EPOCH_W(EPOCH_W), .DATA_W(DATA_W)
    ) dut (.*);

    wire peer0_audit = audit_valid[0];
    wire peer0_transmit = tx_valid[0];
    wire peer1_transmit, peer1_ready;
    if (SESSIONS > 1) begin : g_peer_trace
        assign peer1_transmit = tx_valid[1];
        assign peer1_ready = tx_ready[1];
    end else begin : g_single_trace
        assign peer1_transmit = 0;
        assign peer1_ready = 0;
    end
    wire [15:0] peer0_tag = terminal_tag[0];
    wire [7:0] peer0_retry = retry_tick[0];
    wire [7:0] peer0_attempts = audit_attempts[0];
    wire [2:0] peer0_status = audit_status[0];
    wire [7:0] peer0_tick = terminal_tick[0];
    wire [TICK_W-1:0] native_retry = dut.guard_retry_tick;
    wire native_probe = dut.probe;
    wire native_receipt = dut.guard_valid;
    wire [2:0] native_status = dut.guard_status;
    wire native_retry_known = dut.guard_retry_valid;
    wire [KEY_W-1:0] native_session = dut.guard_session;

    localparam integer INPUT_BITS = 1 + TICK_W + 2*SESSIONS + 1 + 1 + KEY_W + COST_W +
        16 + DATA_W + 2*TICK_W + 1 + 1 + KEY_W + 1 + LEN_W + COST_W + EPOCH_W;
    localparam integer CONTROL_BITS = 7 + 2*EPOCH_W;
    localparam integer PEER_BITS = COUNT_W + 4 + 2*TICK_W + 16 + EPOCH_W + 3 + 2*SUM_W + 2 + 8 + DATA_W;
    wire [CONTROL_BITS-1:0] actual_control =
        {s_ready, s_rejected, time_fault, cfg_ready, active_epoch, cfg_m_valid,
         cfg_m_valid ? cfg_m_status : 2'b0, cfg_m_valid ? cfg_m_epoch : EPOCH_W'(0)};
    wire [PEER_BITS-1:0] actual_peer [0:SESSIONS-1];
    for (genvar lane=0; lane<SESSIONS; lane=lane+1) begin : g_compare
        wire current = audit_valid[lane] || tx_valid[lane];
        wire [16+EPOCH_W+TICK_W-1:0] identity =
            {terminal_tag[lane], terminal_epoch[lane], terminal_tick[lane]};
        wire [3+2*SUM_W+2+8-1:0] audit =
            {audit_status[lane], audit_port_usage[lane], audit_session_usage[lane],
             audit_blocked[lane], audit_attempts[lane]};
        assign actual_peer[lane] = {queued[lane], retry_pending[lane], retry_known[lane],
            retry_tick[lane], audit_valid[lane], tx_valid[lane], current ? identity : '0,
            audit_valid[lane] ? audit : '0, tx_valid[lane] ? tx_data[lane] : '0};
    end

    string vectors, waveform;
    integer file, fields, cycle;
    logic [INPUT_BITS-1:0] stimulus;
    logic [CONTROL_BITS-1:0] expected_control;
    logic [PEER_BITS-1:0] expected_peer;
    initial begin
        rst = 1;
        {now_tick, audit_ready, tx_ready, cfg_m_ready, s_valid, s_session, s_cost, s_tag, s_data,
         s_earliest, s_expiry, cfg_valid, cfg_private, cfg_session, cfg_enable, cfg_window,
         cfg_limit, cfg_expected_epoch} = '0;
        if (!$value$plusargs("vectors=%s", vectors))
            $fatal(1, "Pass +vectors=PATH");
        file = $fopen(vectors, "r");
        if (!file)
            $fatal(1, "Cannot open %s", vectors);
        if ($value$plusargs("wave=%s", waveform)) begin
            $dumpfile(waveform);
            $dumpvars(1, tb_rolling_quota_scheduler);
        end
        cycle = 0;
        fields = $fscanf(file, "%h %h", stimulus, expected_control);
        while (fields == 2) begin
            @(negedge clk);
            {rst, now_tick, audit_ready, tx_ready, cfg_m_ready, s_valid, s_session, s_cost, s_tag,
             s_data, s_earliest, s_expiry, cfg_valid, cfg_private, cfg_session, cfg_enable,
             cfg_window, cfg_limit, cfg_expected_epoch} = stimulus;
            #1;
            if (actual_control !== expected_control)
                $fatal(1, "Cycle %0d tick %0d: expected global %h, got %h",
                       cycle, now_tick, expected_control, actual_control);
            for (integer lane=0; lane<SESSIONS; lane=lane+1) begin
                if ($fscanf(file, "%h", expected_peer) != 1)
                    $fatal(1, "Truncated vector at cycle %0d lane %0d", cycle, lane);
                if (expected_peer !== actual_peer[lane])
                    $fatal(1, "Cycle %0d tick %0d lane %0d: expected %h, got %h", cycle,
                           now_tick, lane, expected_peer, actual_peer[lane]);
            end
            @(posedge clk);
            cycle = cycle + 1;
            fields = $fscanf(file, "%h %h", stimulus, expected_control);
        end
        if (!$feof(file) || cycle == 0)
            $fatal(1, "Incomplete scheduler vector file");
        $display("PASS native rolling quota: %0d cycles, %0d peers, depth %0d", cycle, SESSIONS, DEPTH);
        $fclose(file);
        $finish;
    end
endmodule

`default_nettype wire
