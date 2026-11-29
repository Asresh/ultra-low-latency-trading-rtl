`timescale 1ns/1ps
`default_nettype none

// An optional control-plane companion for ouch_order_session. The ordinary
// notice and network channels connect directly to the existing session core.
module ouch_session_drain #(
    parameter integer ORDER_SLOTS = 8
) (
    input  wire clk,
    input  wire rst,
    input  wire transport_up,
    input  wire time_tick,
    input  wire replaying,
    input  wire close_transport,
    input  ouch_wire_pkg::session_state_t session_state,
    input  wire [63:0] next_sequence,
    input  wire [7:0] live_count,
    input  wire [7:0] pending_count,

    input  wire start_valid,
    output wire start_ready,
    input  wire [15:0] start_tag,
    input  wire [31:0] start_tick_limit,
    output wire drain_busy,
    output wire result_valid,
    input  wire result_ready,
    output logic [2:0] result_status,
    output logic [15:0] result_tag,
    output logic [7:0] result_sent,
    output logic [7:0] result_live,
    output logic [7:0] result_pending,
    output logic [63:0] result_next,

    input  wire host_cmd_valid,
    output wire host_cmd_ready,
    input  ouch_wire_pkg::command_t host_cmd,
    input  wire host_logout_valid,
    output wire host_logout_ready,
    input  wire [7:0] host_query_slot,
    output ouch_wire_pkg::slot_view_t host_query_view,

    output wire core_cmd_valid,
    input  wire core_cmd_ready,
    output ouch_wire_pkg::command_t core_cmd,
    output wire core_logout_valid,
    input  wire core_logout_ready,
    output wire [7:0] core_query_slot,
    input  ouch_wire_pkg::slot_view_t core_query_view,
    input  wire core_tx_last_accepted,
    input  wire core_notice_valid,
    input  ouch_wire_pkg::notice_t core_notice
);
    import ouch_wire_pkg::*;
    localparam logic [2:0] DRAIN_OK = 0, DRAIN_UNAVAILABLE = 1, DRAIN_LINK_LOST = 2,
        DRAIN_TIMEOUT = 3, DRAIN_CLOSE_UNCONFIRMED = 4, DRAIN_CLOSE_FAULT = 5;
    localparam integer SLOT_ADDR_W = ORDER_SLOTS > 1 ? $clog2(ORDER_SLOTS) : 1;
    typedef enum logic [2:0] {IDLE, SCAN, ISSUE, DECISION, LOGOUT, CLOSING, CLOSE_COMMIT, REPORT} phase_t;
    phase_t phase;
    logic [7:0] cursor, sent_count;
    logic [ORDER_SLOTS-1:0] attempted;
    logic [31:0] tick_limit, elapsed;
    logic [15:0] request_tag;
    command_t cancel_command;
    logic logout_queued;

    wire operational = transport_up && session_state == S_ACTIVE && !replaying;
    wire usable = operational && !close_transport;
    wire deadline = tick_limit != 0 && elapsed >= tick_limit;
    wire ours = core_notice_valid && core_notice.kind == N_COMMAND &&
                core_notice.slot == cursor && core_notice.tag == request_tag;
    wire can_cancel = core_query_view.live && core_query_view.pending == P_NONE &&
                      !attempted[SLOT_ADDR_W'(cursor)];

    assign start_ready = !rst && phase == IDLE && !host_cmd_valid && !host_logout_valid;
    assign drain_busy = !rst && phase != IDLE;
    assign result_valid = !rst && phase == REPORT;
    assign host_cmd_ready = !rst && phase == IDLE && core_cmd_ready;
    assign host_logout_ready = !rst && phase == IDLE && core_logout_ready;
    assign core_cmd_valid = !rst && ((phase == IDLE && host_cmd_valid) || (phase == ISSUE && usable));
    assign core_cmd = phase == ISSUE ? cancel_command : host_cmd;
    assign core_logout_valid = !rst && ((phase == IDLE && host_logout_valid) || (phase == LOGOUT && usable));
    assign core_query_slot = phase == IDLE || phase == REPORT ? host_query_slot : cursor;
    assign host_query_view = phase == IDLE || phase == REPORT ? core_query_view : '0;

    initial begin
        if (ORDER_SLOTS < 1 || ORDER_SLOTS > 255)
            $fatal(1, "drain controller supports 1 through 255 order slots");
    end

    task automatic finish(input logic [2:0] status, input logic [15:0] tag, input logic [7:0] sent);
        begin
            phase <= REPORT;
            {result_status,result_tag,result_sent} <= {status,tag,sent};
            {result_live,result_pending,result_next} <= {live_count,pending_count,next_sequence};
        end
    endtask

    task automatic advance_cursor;
        begin
            cursor <= cursor == 8'(ORDER_SLOTS-1) ? 8'd0 : cursor + 1'b1;
        end
    endtask

    function automatic command_t from_live_slot(input logic [7:0] slot, input logic [31:0] ref_id,
                                                input logic [15:0] tag);
        command_t value;
        begin
            value = '0;
            value.kind = CMD_CANCEL;
            value.slot = slot;
            value.tag = tag;
            value.order_ref = ref_id;
            from_live_slot = value;
        end
    endfunction

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {cursor,sent_count,attempted,tick_limit,elapsed,request_tag,cancel_command} <= '0;
            {result_status,result_tag,result_sent,result_live,result_pending,result_next} <= '0;
            logout_queued <= 0;
        end else begin
            if (!transport_up)
                logout_queued <= 0;
            else if (core_logout_valid && core_logout_ready)
                logout_queued <= 1;
            if (time_tick && phase != IDLE && phase != REPORT && !(&elapsed))
                elapsed <= elapsed + 1'b1;
            case (phase)
                IDLE: if (start_valid && start_ready) begin
                    request_tag <= start_tag;
                    tick_limit <= start_tick_limit;
                    {elapsed,cursor,sent_count,attempted} <= '0;
                    if (usable && !logout_queued)
                        phase <= SCAN;
                    else
                        finish(DRAIN_UNAVAILABLE, start_tag, 0);
                end
                SCAN: begin
                    if (!usable)
                        finish(DRAIN_LINK_LOST, request_tag, sent_count);
                    else if (live_count == 0 && pending_count == 0)
                        phase <= LOGOUT;
                    else if (deadline)
                        finish(DRAIN_TIMEOUT, request_tag, sent_count);
                    else if (can_cancel) begin
                        cancel_command <= from_live_slot(cursor,core_query_view.order_ref,request_tag);
                        phase <= ISSUE;
                    end else
                        advance_cursor();
                end
                ISSUE: begin
                    if (!usable)
                        finish(DRAIN_LINK_LOST, request_tag, sent_count);
                    else if (core_cmd_ready)
                        phase <= DECISION;
                end
                DECISION: begin
                    // The native command handshake replaces its notice register.
                    // Observing the new valid word does not consume it for the host.
                    if (ours && core_notice.status == ST_OK) begin
                        attempted[SLOT_ADDR_W'(cursor)] <= 1'b1;
                        sent_count <= sent_count + 1'b1;
                    end
                    if (!usable)
                        finish(DRAIN_LINK_LOST, request_tag,
                               sent_count + 8'(ours && core_notice.status == ST_OK));
                    else if (ours) begin
                        advance_cursor();
                        phase <= SCAN;
                    end
                end
                LOGOUT: begin
                    if (!usable)
                        finish(DRAIN_LINK_LOST, request_tag, sent_count);
                    else if (core_logout_ready)
                        phase <= CLOSING;
                end
                CLOSING: begin
                    if (!operational)
                        finish(DRAIN_LINK_LOST, request_tag, sent_count);
                    // Native logout can launch only into an idle serializer.
                    // Its single final beat may precede an immediate link drop.
                    else if (core_tx_last_accepted)
                        phase <= CLOSE_COMMIT;
                    else if (deadline)
                        finish(DRAIN_CLOSE_UNCONFIRMED, request_tag, sent_count);
                end
                CLOSE_COMMIT: begin
                    // A native RX commit can share the previous TX edge.
                    // Inspect its registered checkpoint and fault outcome.
                    if (session_state == S_FAULT || live_count != 0 || pending_count != 0)
                        finish(DRAIN_CLOSE_FAULT, request_tag, sent_count);
                    else
                        finish(DRAIN_OK, request_tag, sent_count);
                end
                REPORT: if (result_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_DRAIN
    logic initialized = 0;
    always @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (rst)
            assert(!start_ready && !core_cmd_valid && !core_logout_valid && !result_valid);
        if (initialized && !rst && $past(!rst)) begin
            assert(cursor < ORDER_SLOTS);
            if (drain_busy)
                assert(!host_cmd_ready && !host_logout_ready && !start_ready);
            if (phase == ISSUE) begin
                assert(cancel_command.kind == CMD_CANCEL && cancel_command.quantity == 0);
                assert(cancel_command.slot == cursor && cancel_command.tag == request_tag);
            end
            if ($past(phase == ISSUE && usable && !core_cmd_ready) && usable)
                assert(phase == ISSUE && core_cmd_valid && core_cmd == $past(core_cmd));
            if ($past(result_valid && !result_ready)) begin
                assert(result_valid);
                assert({result_status,result_tag,result_sent,result_live,result_pending,result_next} ==
                       $past({result_status,result_tag,result_sent,result_live,result_pending,result_next}));
            end
            if (phase == LOGOUT && $past(phase != LOGOUT))
                assert($past(phase == SCAN && usable && live_count == 0 && pending_count == 0));
            if (phase == CLOSE_COMMIT)
                assert($past(phase == CLOSING && operational && core_tx_last_accepted));
            if (result_valid && !$past(result_valid) && result_status == DRAIN_OK)
                assert($past(phase == CLOSE_COMMIT && session_state != S_FAULT &&
                             live_count == 0 && pending_count == 0));
        end
    end
`endif
endmodule

`default_nettype wire
