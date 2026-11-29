`timescale 1ns/1ps
`default_nettype none

// Forward exact admitted payloads to the egress adapter and every receipt to
// the audit consumer. The sink handshakes are independent and can drain in
// either order. Charges belong to admission, earlier than the final TX edge.
module sliding_quota_gate #(
    parameter integer DATA_W = 64,
    parameter integer SESSIONS = 5,
    parameter integer COST_W = 12,
    parameter integer TICK_W = 40,
    parameter integer HISTORY_LOG = 3,
    parameter integer EPOCH_W = 12,
    localparam integer KEY_W = $clog2(SESSIONS+1),
    localparam integer LEN_W = HISTORY_LOG+1,
    localparam integer SUM_W = COST_W+LEN_W,
    localparam integer AUDIT_W = 22+KEY_W+2*TICK_W+EPOCH_W+2*SUM_W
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

    input wire s_valid,
    output wire s_ready,
    input wire [KEY_W-1:0] s_session,
    input wire [TICK_W-1:0] s_tick,
    input wire [COST_W-1:0] s_cost,
    input wire [15:0] s_tag,
    input wire [DATA_W-1:0] s_data,
    output wire a_valid,
    input wire a_ready,
    output wire [AUDIT_W-1:0] a_data,
    output wire tx_valid,
    input wire tx_ready,
    output wire [15:0] tx_tag,
    output wire [DATA_W-1:0] tx_data
);
    wire m_valid,m_ready,m_retry_valid;
    wire [2:0] m_status;
    wire [KEY_W-1:0] m_session;
    wire [15:0] m_tag;
    wire [TICK_W-1:0] m_tick,m_retry_tick;
    wire [EPOCH_W-1:0] m_epoch;
    wire [SUM_W-1:0] m_port_usage,m_session_usage;
    wire [1:0] m_blocked;
    logic [DATA_W-1:0] payload;
    logic audit_delivered,tx_delivered;
    wire forwarding = m_status==0;

    sliding_quota_guard #(.SESSIONS(SESSIONS),.COST_W(COST_W),.TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG),.EPOCH_W(EPOCH_W)) guard (.*);
    assign a_valid = m_valid && !audit_delivered;
    assign tx_valid = m_valid && forwarding && !tx_delivered;
    assign m_ready = (a_ready || audit_delivered) && (!forwarding || tx_delivered || tx_ready);
    assign a_data = {m_status,m_session,m_tag,m_tick,m_epoch,m_port_usage,m_session_usage,
                     m_blocked,m_retry_valid,m_retry_tick};
    assign tx_data = payload;
    assign tx_tag = m_tag;

    always_ff @(posedge clk) begin
        if (rst) begin
            {payload,audit_delivered,tx_delivered} <= '0;
        end else begin
            if (s_ready && s_valid)
                payload <= s_data;
            if (m_valid && m_ready) begin
                {audit_delivered,tx_delivered} <= '0;
            end else begin
                if (a_valid && a_ready)
                    audit_delivered <= 1;
                if (tx_valid && tx_ready)
                    tx_delivered <= 1;
            end
        end
    end
endmodule

`default_nettype wire
