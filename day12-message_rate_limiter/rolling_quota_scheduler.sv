`timescale 1ns/1ps
`default_nettype none

module rolling_quota_scheduler #(
    parameter integer SESSIONS = 4,
    parameter integer DEPTH = 4,
    parameter integer COST_W = 12,
    parameter integer TICK_W = 40,
    parameter integer HISTORY_LOG = 3,
    parameter integer EPOCH_W = 12,
    parameter integer DATA_W = 64,
    localparam integer KEY_W = $clog2(SESSIONS+1),
    localparam integer LEN_W = HISTORY_LOG+1,
    localparam integer SUM_W = COST_W+LEN_W,
    localparam integer COUNT_W = $clog2(DEPTH+1),
    localparam integer ADDR_W = DEPTH == 1 ? 1 : $clog2(DEPTH)
) (
    input  wire clk,
    input  wire rst,
    input  wire [TICK_W-1:0] now_tick,
    output wire time_fault,
    input  wire cfg_valid,
    output wire cfg_ready,
    input  wire cfg_private,
    input  wire [KEY_W-1:0] cfg_session,
    input  wire cfg_enable,
    input  wire [LEN_W-1:0] cfg_window,
    input  wire [COST_W-1:0] cfg_limit,
    input  wire [EPOCH_W-1:0] cfg_expected_epoch,
    output wire [EPOCH_W-1:0] active_epoch,
    output wire cfg_m_valid,
    input  wire cfg_m_ready,
    output wire [1:0] cfg_m_status,
    output wire [EPOCH_W-1:0] cfg_m_epoch,

    input  wire s_valid,
    output wire s_ready,
    output wire s_rejected,
    input  wire [KEY_W-1:0] s_session,
    input  wire [COST_W-1:0] s_cost,
    input  wire [15:0] s_tag,
    input  wire [DATA_W-1:0] s_data,
    input  wire [TICK_W-1:0] s_earliest,
    input  wire [TICK_W-1:0] s_expiry,

    output wire [SESSIONS-1:0] audit_valid,
    input  wire [SESSIONS-1:0] audit_ready,
    output logic [SESSIONS-1:0][2:0] audit_status,
    output logic [SESSIONS-1:0][15:0] terminal_tag,
    output logic [SESSIONS-1:0][EPOCH_W-1:0] terminal_epoch,
    output logic [SESSIONS-1:0][TICK_W-1:0] terminal_tick,
    output logic [SESSIONS-1:0][SUM_W-1:0] audit_port_usage,
    output logic [SESSIONS-1:0][SUM_W-1:0] audit_session_usage,
    output logic [SESSIONS-1:0][1:0] audit_blocked,
    output logic [SESSIONS-1:0][7:0] audit_attempts,
    output wire [SESSIONS-1:0] tx_valid,
    input  wire [SESSIONS-1:0] tx_ready,
    output logic [SESSIONS-1:0][DATA_W-1:0] tx_data,

    output logic [SESSIONS-1:0][COUNT_W-1:0] queued,
    output logic [SESSIONS-1:0] retry_pending,
    output logic [SESSIONS-1:0] retry_known,
    output logic [SESSIONS-1:0][TICK_W-1:0] retry_tick
);
    localparam logic [2:0] ADMITTED = 0, EXPIRED = 1, DISABLED = 2,
        IMPOSSIBLE = 3, CLOCK_FAULT = 4, GUARD_REJECT = 5;

    localparam logic [2:0] GUARD_PASS = 0, GUARD_LIMITED = 1,
        GUARD_BAD_TICK = 4, GUARD_DISABLED = 5, GUARD_IMPOSSIBLE = 6;

    typedef struct packed {
        logic [COST_W-1:0] cost;
        logic [15:0] tag;
        logic [DATA_W-1:0] data;
        logic [TICK_W-1:0] earliest;
        logic [TICK_W-1:0] expiry;
    } entry_t;

    wire [COST_W-1:0] front_cost [SESSIONS];
    wire [15:0] front_tag [SESSIONS];
    wire [TICK_W-1:0] front_expiry [SESSIONS];
    logic [SESSIONS-1:0] eligible, vacant, push, pop;
    logic found, inflight;
    logic [KEY_W-1:0] chosen, cursor, owner;
    logic have_time, clock_stopped;
    logic [TICK_W-1:0] last_tick;

    wire clock_bad = clock_stopped || (have_time && now_tick < last_tick);
    assign time_fault = !rst && clock_bad;
    wire ingress_key_valid = int'(s_session) < SESSIONS;
    wire malformed = !ingress_key_valid || s_cost == 0 || s_earliest >= s_expiry ||
                     s_expiry <= now_tick || clock_bad;
    assign s_ready = !rst && (malformed ||
        (ingress_key_valid && (queued[int'(s_session)] < COUNT_W'(DEPTH) || pop[int'(s_session)])));
    assign s_rejected = s_valid && s_ready && malformed;

    always_comb begin
        found = 0;
        chosen = '0;
        for (integer offset = SESSIONS-1; offset >= 0; offset = offset-1) begin
            integer lane;
            lane = int'(cursor) + offset;
            if (lane >= SESSIONS)
                lane = lane - SESSIONS;
            if (eligible[lane]) begin
                found = 1;
                chosen = KEY_W'(lane);
            end
        end
    end

    wire guard_ready, guard_valid;
    wire [2:0] guard_status;
    wire [KEY_W-1:0] guard_session;
    wire [15:0] guard_tag;
    wire [TICK_W-1:0] guard_tick, guard_retry_tick;
    wire [EPOCH_W-1:0] guard_epoch;
    wire [SUM_W-1:0] guard_port_usage, guard_session_usage;
    wire [1:0] guard_blocked;
    wire guard_retry_valid;
    wire selected_valid = !rst && !inflight && found;
    wire local_reply = selected_valid && (clock_bad || now_tick >= front_expiry[int'(chosen)]);
    // The guard grants an immediate transfer. No offer is left across a profile update.
    wire probe = selected_valid && !local_reply && guard_ready;
    wire guard_reply = inflight && guard_valid;
    wire guard_done = guard_reply && guard_status != GUARD_LIMITED;

    sliding_quota_guard #(
        .SESSIONS(SESSIONS), .COST_W(COST_W), .TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG), .EPOCH_W(EPOCH_W)
    ) guard (
        .clk, .rst, .cfg_valid, .cfg_ready, .cfg_private, .cfg_session, .cfg_enable,
        .cfg_window, .cfg_limit, .cfg_expected_epoch, .active_epoch,
        .cfg_m_valid, .cfg_m_ready, .cfg_m_status, .cfg_m_epoch,
        .s_valid(probe), .s_ready(guard_ready), .s_session(chosen), .s_tick(now_tick),
        .s_cost(front_cost[int'(chosen)]), .s_tag(front_tag[int'(chosen)]),
        .m_valid(guard_valid), .m_ready(inflight), .m_status(guard_status),
        .m_session(guard_session), .m_tag(guard_tag), .m_tick(guard_tick), .m_epoch(guard_epoch),
        .m_port_usage(guard_port_usage), .m_session_usage(guard_session_usage),
        .m_blocked(guard_blocked), .m_retry_valid(guard_retry_valid), .m_retry_tick(guard_retry_tick)
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            {have_time, clock_stopped, last_tick} <= '0;
            {inflight, owner, cursor} <= '0;
        end else begin
            have_time <= 1;
            if (clock_bad)
                clock_stopped <= 1;
            else
                last_tick <= now_tick;

            if (probe || local_reply)
                cursor <= chosen == KEY_W'(SESSIONS-1) ? '0 : chosen + 1'b1;
            if (probe) begin
                inflight <= 1;
                owner <= chosen;
            end else if (guard_reply) begin
                inflight <= 0;
            end
        end
    end

    function automatic [ADDR_W-1:0] next_slot(input [ADDR_W-1:0] index);
        return index == ADDR_W'(DEPTH-1) ? '0 : index + 1'b1;
    endfunction

    for (genvar lane = 0; lane < SESSIONS; lane = lane+1) begin : g_session
        entry_t slots [0:DEPTH-1];
        entry_t head_entry;
        logic [ADDR_W-1:0] rd_slot, wr_slot;
        logic [7:0] attempts;
        logic [EPOCH_W-1:0] retry_epoch;
        logic audit_outstanding, tx_outstanding;

        assign head_entry = slots[rd_slot];
        assign front_cost[lane] = head_entry.cost;
        assign front_tag[lane] = head_entry.tag;
        assign front_expiry[lane] = head_entry.expiry;
        assign audit_valid[lane] = !rst && audit_outstanding;
        assign tx_valid[lane] = !rst && tx_outstanding;
        assign vacant[lane] = (!audit_outstanding || audit_ready[lane]) &&
                              (!tx_outstanding || tx_ready[lane]);
        wire due = !retry_pending[lane] || retry_epoch != active_epoch ||
                   (retry_known[lane] && now_tick >= retry_tick[lane]);
        assign eligible[lane] = queued[lane] != 0 && vacant[lane] &&
            (clock_bad || now_tick >= head_entry.expiry || (now_tick >= head_entry.earliest && due));

        wire this_probe = probe && chosen == KEY_W'(lane);
        wire this_local = local_reply && chosen == KEY_W'(lane);
        wire this_receipt = guard_reply && owner == KEY_W'(lane);
        wire this_done = guard_done && owner == KEY_W'(lane);
        assign push[lane] = s_valid && s_ready && !malformed && s_session == KEY_W'(lane);
        assign pop[lane] = this_done || this_local;

        wire [2:0] terminal_status = this_local ? (clock_bad ? CLOCK_FAULT : EXPIRED) :
            guard_session != KEY_W'(lane) ? GUARD_REJECT :
            guard_status == GUARD_PASS ? ADMITTED : guard_status == GUARD_DISABLED ? DISABLED :
            guard_status == GUARD_IMPOSSIBLE ? IMPOSSIBLE : guard_status == GUARD_BAD_TICK ?
            CLOCK_FAULT : GUARD_REJECT;

        always_ff @(posedge clk) begin
            if (rst) begin
                {rd_slot, wr_slot, queued[lane]} <= '0;
                {retry_pending[lane], retry_known[lane], retry_tick[lane], retry_epoch, attempts} <= '0;
                {audit_outstanding, tx_outstanding, audit_status[lane], terminal_tag[lane],
                 terminal_epoch[lane], terminal_tick[lane], audit_port_usage[lane],
                 audit_session_usage[lane], audit_blocked[lane], audit_attempts[lane], tx_data[lane]} <= '0;
            end else begin
                if (push[lane]) begin
                    slots[wr_slot] <= {s_cost, s_tag, s_data, s_earliest, s_expiry};
                    wr_slot <= next_slot(wr_slot);
                end
                case ({push[lane], pop[lane]})
                    2'b10: queued[lane] <= queued[lane] + 1'b1;
                    2'b01: queued[lane] <= queued[lane] - 1'b1;
                    default: ;
                endcase

                if (audit_ready[lane])
                    audit_outstanding <= 0;
                if (tx_ready[lane])
                    tx_outstanding <= 0;

                if (this_probe && !(&attempts))
                    attempts <= attempts + 1'b1;
                if (this_receipt && !this_done) begin
                    retry_pending[lane] <= 1;
                    retry_known[lane] <= guard_retry_valid;
                    retry_tick[lane] <= guard_retry_valid ? guard_retry_tick : '0;
                    retry_epoch <= guard_epoch;
                end
                if (pop[lane]) begin
                    rd_slot <= next_slot(rd_slot);
                    {retry_pending[lane], retry_known[lane], retry_tick[lane], retry_epoch, attempts} <= '0;
                    audit_outstanding <= 1;
                    tx_outstanding <= terminal_status == ADMITTED;
                    audit_status[lane] <= terminal_status;
                    terminal_tag[lane] <= this_local ? head_entry.tag : guard_tag;
                    terminal_epoch[lane] <= this_local ? active_epoch : guard_epoch;
                    terminal_tick[lane] <= this_local ? now_tick : guard_tick;
                    audit_port_usage[lane] <= this_local ? '0 : guard_port_usage;
                    audit_session_usage[lane] <= this_local ? '0 : guard_session_usage;
                    audit_blocked[lane] <= this_local ? '0 : guard_blocked;
                    audit_attempts[lane] <= attempts;
                    tx_data[lane] <= head_entry.data;
                end
            end
        end

`ifdef FORMAL_ROLLING_DEFERRED
        always @(posedge clk) if (!rst) begin
            assert(queued[lane] <= COUNT_W'(DEPTH));
            if (pop[lane])
                assert(queued[lane] != 0 && vacant[lane]);
            if (push[lane] && queued[lane] == COUNT_W'(DEPTH))
                assert(pop[lane]);
            if (this_probe) begin
                assert(queued[lane] != 0 && vacant[lane] && due);
                assert(!clock_bad && head_entry.earliest <= now_tick && now_tick < head_entry.expiry);
            end
            if (this_receipt)
                assert(guard_session == KEY_W'(lane) && guard_tag == head_entry.tag);
            if (formal_started && !$past(rst)) begin
                if ($past(audit_valid[lane] && !audit_ready[lane]))
                    assert(audit_valid[lane] && $stable({audit_status[lane], terminal_tag[lane],
                        terminal_epoch[lane], terminal_tick[lane], audit_port_usage[lane],
                        audit_session_usage[lane], audit_blocked[lane], audit_attempts[lane]}));
                if ($past(tx_valid[lane] && !tx_ready[lane]))
                    assert(tx_valid[lane] && $stable({tx_data[lane], terminal_tag[lane],
                        terminal_epoch[lane], terminal_tick[lane]}));
                if (tx_valid[lane] && !$past(tx_valid[lane]))
                    assert($past(this_done && guard_status == GUARD_PASS));
            end
        end
`endif
    end

`ifdef FORMAL_ROLLING_DEFERRED
    logic formal_started = 0;
    always @(posedge clk) begin
        formal_started <= 1;
        if (!formal_started)
            assume(rst);
    end
`endif
endmodule

`default_nettype wire
