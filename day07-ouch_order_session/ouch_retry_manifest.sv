`timescale 1ns/1ps
`default_nettype none

module ouch_retry_manifest #(
    parameter integer ORDER_SLOTS = 8,
    parameter integer SOCKET_EPOCH_BITS = 32,
    localparam integer SLOT_W = ORDER_SLOTS > 1 ? $clog2(ORDER_SLOTS) : 1
) (
    input wire clk,
    input wire rst,
    input wire transport_up,
    input wire attach_ready,
    input wire [79:0] session_id,
    input wire [63:0] next_sequence,
    input wire cmd_valid,
    input ouch_wire_pkg::command_t cmd,
    input wire retry_enqueued,
    output ouch_wire_pkg::status_t retry_policy_status,
    output wire [7:0] inspect_slot,
    input ouch_wire_pkg::order_state_t inspected,
    input wire manifest_valid,
    output wire manifest_ready,
    input ouch_wire_pkg::manifest_request_t manifest_request,
    output wire manifest_result_valid,
    input wire manifest_result_ready,
    output ouch_wire_pkg::manifest_result_t manifest_result,
    output wire [31:0] socket_epoch,
    output wire epoch_exhausted,
    output wire manifest_live,
    output wire [63:0] last_manifest_id,
    output wire [ORDER_SLOTS-1:0] spent_mask
);
    import ouch_wire_pkg::*;
    logic previous_link, exhausted, held;
    logic [SOCKET_EPOCH_BITS-1:0] epoch;
    logic staging, active, published_page;
    logic [63:0] stage_id, stage_next, active_next, manifest_id;
    logic [31:0] stage_epoch, active_epoch;
    logic [79:0] stage_session, active_session;
    logic [7:0] stage_count, expected_count;
    logic [ORDER_SLOTS-1:0] staged, approved, spent;
    command_t copies [0:1][0:ORDER_SLOTS-1];
    manifest_result_t reply, response_d;

    wire issuing_retry = cmd_valid && cmd.kind == CMD_RETRY;
    wire retry_slot_ok = cmd.slot < 8'(ORDER_SLOTS);
    wire row_slot_ok = manifest_request.slot < 8'(ORDER_SLOTS);
    wire [SLOT_W-1:0] cmd_index = SLOT_W'(cmd.slot);
    wire [SLOT_W-1:0] entry_index = SLOT_W'(manifest_request.slot);
    wire link_current = !rst && transport_up && previous_link && attach_ready && !exhausted;
    wire request_context = link_current && manifest_request.socket_epoch == socket_epoch &&
                           manifest_request.session_id == session_id &&
                           manifest_request.next_sequence == next_sequence;
    wire stage_context = link_current && stage_epoch == socket_epoch &&
                         stage_session == session_id && stage_next == next_sequence;
    wire process_request = manifest_valid && manifest_ready;
    wire apply_request = process_request && response_d.status == MANIFEST_OK;

    initial begin
        if (ORDER_SLOTS < 1 || ORDER_SLOTS > 255 || SOCKET_EPOCH_BITS < 1 || SOCKET_EPOCH_BITS > 32)
            $fatal(1,"unsupported retry manifest slot or epoch width");
    end

    assign socket_epoch = 32'(epoch);
    assign epoch_exhausted = exhausted;
    assign last_manifest_id = manifest_id;
    assign spent_mask = spent;
    assign manifest_live = link_current && active && active_epoch == socket_epoch &&
                           active_session == session_id && active_next == next_sequence;
    assign manifest_ready = !rst && (!held || manifest_result_ready) &&
                            (manifest_request.op != MANIFEST_ROW || !issuing_retry);
    assign manifest_result_valid = !rst && held;
    assign manifest_result = reply;
    assign inspect_slot = issuing_retry ? cmd.slot : manifest_request.slot;

    always @* begin
        retry_policy_status = ST_OK;
        if (issuing_retry && retry_slot_ok) begin
            if (!active || !approved[cmd_index])
                retry_policy_status = ST_RECOVERY_REQUIRED;
            else if (!manifest_live || inspected.view.pending == P_NONE ||
                     inspected.pending_command != copies[published_page][cmd_index])
                retry_policy_status = ST_RECOVERY_STALE;
            else if (spent[cmd_index])
                retry_policy_status = ST_RECOVERY_SPENT;
        end
    end

    always @* begin
        response_d.op = manifest_request.op;
        response_d.id = manifest_request.id;
        response_d.slot = manifest_request.slot;
        response_d.count = staging ? stage_count : 0;
        response_d.status = MANIFEST_OK;
        case (manifest_request.op)
            MANIFEST_BEGIN: begin
                if (staging)
                    response_d.status = MANIFEST_STATE;
                else if (manifest_request.id <= manifest_id)
                    response_d.status = MANIFEST_ID;
                else if (!request_context)
                    response_d.status = MANIFEST_CONTEXT;
                else if (manifest_request.count > 8'(ORDER_SLOTS))
                    response_d.status = MANIFEST_COUNT;
            end
            MANIFEST_ROW, MANIFEST_COMMIT, MANIFEST_ABORT: begin
                if (!staging)
                    response_d.status = MANIFEST_STATE;
                else if (manifest_request.id != stage_id)
                    response_d.status = MANIFEST_ID;
                else if (manifest_request.op == MANIFEST_ABORT)
                    response_d.count = 0;
                else if (!stage_context)
                    response_d.status = MANIFEST_CONTEXT;
                else if (manifest_request.op == MANIFEST_COMMIT) begin
                    if (stage_count != expected_count)
                        response_d.status = MANIFEST_COUNT;
                end else if (!row_slot_ok || inspected.view.pending == P_NONE ||
                             manifest_request.command != inspected.pending_command)
                    response_d.status = MANIFEST_ENTRY;
                else if (staged[entry_index])
                    response_d.status = MANIFEST_DUPLICATE;
                else if (stage_count == expected_count)
                    response_d.status = MANIFEST_COUNT;
                else
                    response_d.count = stage_count + 1'b1;
            end
            default: response_d.status = MANIFEST_STATE;
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {previous_link,exhausted,held,epoch,staging,active,published_page} <= '0;
            {stage_id,stage_next,active_next,manifest_id,stage_epoch,active_epoch} <= '0;
            {stage_session,active_session,stage_count,expected_count,staged,approved,spent,reply} <= '0;
        end else begin
            previous_link <= transport_up;
            if (transport_up && !previous_link) begin
                if (&epoch)
                    exhausted <= 1;
                else
                    epoch <= epoch + 1'b1;
            end
            if (manifest_ready) begin
                held <= manifest_valid;
                if (manifest_valid)
                    reply <= response_d;
            end else if (manifest_result_ready) begin
                held <= 0;
            end
            if (!transport_up) begin
                staging <= 0;
                active <= 0;
                spent <= '0;
            end else begin
                if (retry_enqueued && retry_slot_ok)
                    spent[cmd_index] <= 1;
                if (apply_request) begin
                    case (manifest_request.op)
                        MANIFEST_BEGIN: begin
                            staging <= 1;
                            {stage_id,stage_next,stage_epoch,stage_session} <= {
                                manifest_request.id,manifest_request.next_sequence,
                                manifest_request.socket_epoch,manifest_request.session_id
                            };
                            expected_count <= manifest_request.count;
                            {staged,stage_count} <= '0;
                        end
                        MANIFEST_ROW: begin
                            copies[!published_page][entry_index] <= inspected.pending_command;
                            staged[entry_index] <= 1;
                            stage_count <= stage_count + 1'b1;
                        end
                        MANIFEST_COMMIT: begin
                            staging <= 0;
                            active <= 1;
                            published_page <= !published_page;
                            {manifest_id,active_next,active_epoch,active_session,approved} <=
                                {stage_id,stage_next,stage_epoch,stage_session,staged};
                        end
                        MANIFEST_ABORT: staging <= 0;
                        default: staging <= 0;
                    endcase
                end
            end
        end
    end

`ifdef FORMAL_RETRY_MANIFEST
    logic formal_started = 0;
    wire commit_now = apply_request && manifest_request.op == MANIFEST_COMMIT;
    always @(posedge clk) begin
        formal_started <= 1;
        if (!formal_started)
            assume(rst);
        if (retry_enqueued)
            assume(!rst && issuing_retry && retry_slot_ok && retry_policy_status == ST_OK);
        if (rst)
            assert(!manifest_ready && !manifest_live && !manifest_result_valid);
        if (formal_started && !rst && $past(!rst)) begin
            if ($past(manifest_result_valid && !manifest_result_ready))
                assert(manifest_result_valid && manifest_result == $past(manifest_result));
            assert(manifest_id >= $past(manifest_id));
            if (!$past(commit_now))
                assert(manifest_id == $past(manifest_id) && published_page == $past(published_page));
            else begin
                assert(manifest_id == $past(stage_id) && approved == $past(staged));
                assert(published_page != $past(published_page));
            end
            if (issuing_retry && retry_slot_ok && retry_policy_status == ST_OK)
                assert(manifest_live && approved[cmd_index] && !spent[cmd_index]);
            if ($past(retry_enqueued && transport_up))
                assert(spent[SLOT_W'($past(cmd.slot))]);
            if ($past(exhausted))
                assert(exhausted && !manifest_live);
            if ($past(!transport_up))
                assert(!active && !staging && spent == '0);
            if ($past(transport_up && !previous_link && (&epoch)))
                assert(exhausted && socket_epoch == $past(socket_epoch));
        end
    end
`endif
endmodule

`default_nettype wire
