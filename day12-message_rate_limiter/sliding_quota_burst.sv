`timescale 1ns/1ps
`default_nettype none

// Stage all messages then ask the native rolling quota guard for a single
// joint debit. Only a passed aggregate cost opens the ordered payload path.
module sliding_quota_burst #(
    parameter integer SESSIONS = 5,
    parameter integer DEPTH = 8,
    parameter integer COST_W = 12,
    parameter integer TICK_W = 40,
    parameter integer HISTORY_LOG = 3,
    parameter integer EPOCH_W = 12,
    parameter integer DATA_W = 96,
    localparam integer KEY_W = $clog2(SESSIONS+1),
    localparam integer LEN_W = HISTORY_LOG+1,
    localparam integer COUNT_W = $clog2(DEPTH+1)
) (
    input wire clk,
    input wire rst,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire cfg_private,
    input wire [KEY_W-1:0] cfg_session,
    input wire cfg_enable,
    input wire [LEN_W-1:0] cfg_window,
    input wire [COST_W-1:0] cfg_limit,
    input wire [EPOCH_W-1:0] cfg_expected_epoch,
    output wire [EPOCH_W-1:0] active_epoch,
    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output wire [1:0] cfg_m_status,
    output wire [EPOCH_W-1:0] cfg_m_epoch,

    input wire begin_valid,
    output wire begin_ready,
    input wire [15:0] begin_tag,
    input wire [KEY_W-1:0] begin_session,
    input wire [TICK_W-1:0] begin_tick,
    input wire [COUNT_W-1:0] begin_count,
    input wire row_valid,
    output wire row_ready,
    input wire [15:0] row_tag,
    input wire [COST_W-1:0] row_cost,
    input wire row_last,
    input wire [DATA_W-1:0] row_data,
    input wire abort_valid,
    output wire abort_ready,

    output wire m_valid,
    input wire m_ready,
    output wire [15:0] m_tag,
    output wire [COUNT_W-1:0] m_index,
    output wire [COST_W-1:0] m_cost,
    output wire m_last,
    output wire [DATA_W-1:0] m_data,

    output wire done_valid,
    input wire done_ready,
    output wire [15:0] done_tag,
    output logic [3:0] done_status,
    output logic [COUNT_W-1:0] done_sent,
    output logic [EPOCH_W-1:0] done_epoch,
    output logic done_retry_valid,
    output logic [TICK_W-1:0] done_retry_tick,
    output wire [COST_W-1:0] done_total_cost
);
    localparam integer INDEX_W = DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam integer SUM_W = COST_W+LEN_W;
    localparam logic [3:0] BAD_COUNT=8,BAD_ROW=9,BAD_COST=10,SUM_OVERFLOW=11,ABORTED=12;
    typedef enum logic [2:0] {IDLE,LOAD,ISSUE,DECIDE,DELIVER,REPORT} phase_t;
    phase_t phase;

    logic [15:0] saved_tag;
    logic [KEY_W-1:0] saved_session;
    logic [TICK_W-1:0] saved_tick;
    logic [COUNT_W-1:0] saved_count,loaded;
    logic [COST_W-1:0] total;
    logic [COST_W-1:0] costs [0:DEPTH-1];
    logic [DATA_W-1:0] data [0:DEPTH-1];
    wire [COST_W:0] offered_total={1'b0,total}+{1'b0,row_cost};
    wire [COUNT_W-1:0] next_ordinal=loaded+1'b1;
    wire [INDEX_W-1:0] write_at=INDEX_W'(loaded);
    wire [INDEX_W-1:0] read_at=INDEX_W'(done_sent);

    wire check_ready,check_valid,check_retry_valid;
    wire [2:0] check_status;
    wire [EPOCH_W-1:0] check_epoch;
    wire [TICK_W-1:0] check_retry_tick;
    wire [KEY_W-1:0] unused_session;
    wire [TICK_W-1:0] unused_tick;
    wire [15:0] unused_tag;
    wire [SUM_W-1:0] unused_port_usage,unused_session_usage;
    wire [1:0] unused_scopes;

    sliding_quota_guard #(.SESSIONS(SESSIONS),.COST_W(COST_W),.TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG),.EPOCH_W(EPOCH_W)) guard (
        .clk,.rst,.cfg_valid,.cfg_ready,.cfg_private,.cfg_session,.cfg_enable,.cfg_window,.cfg_limit,
        .cfg_expected_epoch,.active_epoch,.cfg_m_valid,.cfg_m_ready,.cfg_m_status,.cfg_m_epoch,
        .s_valid(phase==ISSUE),.s_ready(check_ready),.s_session(saved_session),
        .s_tick(saved_tick),.s_cost(total),.s_tag(saved_tag),.m_valid(check_valid),
        .m_ready(phase==DECIDE),.m_status(check_status),.m_session(unused_session),
        .m_tag(unused_tag),.m_tick(unused_tick),.m_epoch(check_epoch),
        .m_port_usage(unused_port_usage),.m_session_usage(unused_session_usage),
        .m_blocked(unused_scopes),.m_retry_valid(check_retry_valid),.m_retry_tick(check_retry_tick)
    );

    assign begin_ready=!rst && phase==IDLE;
    assign abort_ready=!rst && phase==LOAD;
    assign row_ready=abort_ready && !abort_valid;
    assign m_valid=!rst && phase==DELIVER;
    assign m_index=done_sent;
    assign m_tag=saved_tag;
    assign m_cost=costs[read_at];
    assign m_data=data[read_at];
    assign m_last=done_sent+1'b1==saved_count;
    assign done_valid=!rst && phase==REPORT;
    assign done_tag=saved_tag;
    assign done_total_cost=total;

    task automatic reject(input logic [3:0] status);
        begin
            done_status <= status;
            done_epoch <= active_epoch;
            phase <= REPORT;
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {saved_tag,saved_session,saved_tick,saved_count,loaded,total,done_status,done_sent,
             done_epoch,done_retry_valid,done_retry_tick} <= '0;
        end else begin
            case (phase)
                IDLE: if (begin_valid) begin
                    {saved_tag,saved_session,saved_tick,saved_count} <=
                        {begin_tag,begin_session,begin_tick,begin_count};
                    {loaded,total,done_status,done_sent,done_epoch,done_retry_valid,done_retry_tick} <= '0;
                    if (begin_count==0 || int'(begin_count)>DEPTH)
                        reject(BAD_COUNT);
                    else
                        phase <= LOAD;
                end
                LOAD: if (abort_valid) begin
                    reject(ABORTED);
                end else if (row_valid) begin
                    if (row_tag!=saved_tag || row_last!=(next_ordinal==saved_count))
                        reject(BAD_ROW);
                    else if (row_cost==0)
                        reject(BAD_COST);
                    else if (offered_total[COST_W])
                        reject(SUM_OVERFLOW);
                    else begin
                        {costs[write_at],data[write_at]} <= {row_cost,row_data};
                        loaded <= next_ordinal;
                        total <= offered_total[COST_W-1:0];
                        if (row_last)
                            phase <= ISSUE;
                    end
                end
                ISSUE: if (check_ready)
                    phase <= DECIDE;
                DECIDE: if (check_valid) begin
                    {done_status,done_epoch,done_retry_valid,done_retry_tick} <=
                        {4'(check_status),check_epoch,check_retry_valid,check_retry_tick};
                    if (check_status==0)
                        phase <= DELIVER;
                    else
                        phase <= REPORT;
                end
                DELIVER: if (m_ready) begin
                    done_sent <= done_sent+1'b1;
                    if (m_last)
                        phase <= REPORT;
                end
                REPORT: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_BURST
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_tag,m_index,m_cost,m_last,m_data}));
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_tag,done_status,done_sent,done_epoch,
                    done_retry_valid,done_retry_tick,done_total_cost}));
            if (m_valid)
                assert(done_status==0 && loaded==saved_count && done_sent<saved_count && m_cost!=0);
            if (done_valid && done_status==0)
                assert(done_sent==saved_count);
            if (done_valid && done_status!=0)
                assert(done_sent==0);
            if (phase==ISSUE)
                assert(loaded==saved_count && total!=0);
            cover(done_valid && done_status==0 && done_sent>=2);
            cover(done_valid && done_status==SUM_OVERFLOW);
            cover(done_valid && done_status==1 && done_retry_valid);
        end
    end
`endif
endmodule

`default_nettype wire
