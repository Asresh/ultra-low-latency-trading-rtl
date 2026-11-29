`timescale 1ns/1ps
`default_nettype none

// Compare a complete, independently supplied venue statement against a
// revision-qualified native ledger snapshot. The native ledger stays live.
module drop_copy_close_statement #(
    parameter integer NAMESPACES=3,
    parameter integer SLOTS=12,
    parameter integer REV_W=32,
    parameter integer ID_W=32,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(SLOTS+1),
    localparam integer POS_W=25+COUNT_W,
    localparam integer CASH_W=57+COUNT_W,
    localparam integer ROW_W=16+POS_W+CASH_W+COUNT_W
) (
    input wire clk,rst,
    input wire [REV_W-1:0] ledger_revision,
    input wire ledger_quiescent,
    input wire [NAMESPACES*16-1:0] ledger_epochs,
    input wire [NAMESPACES*POS_W-1:0] ledger_positions,
    input wire [NAMESPACES*CASH_W-1:0] ledger_cash,
    input wire [NAMESPACES*COUNT_W-1:0] ledger_open,

    input wire request_valid,
    output wire request_ready,
    input wire [ID_W-1:0] request_id,
    input wire [REV_W-1:0] request_revision,
    input wire row_valid,
    output wire row_ready,
    input wire [ID_W-1:0] row_id,
    input wire [NS_W-1:0] row_namespace,
    input wire [15:0] row_epoch,
    input wire signed [POS_W-1:0] row_position,
    input wire signed [CASH_W-1:0] row_cash,
    input wire [COUNT_W-1:0] row_open,
    input wire seal_valid,
    output wire seal_ready,
    input wire [ID_W-1:0] seal_id,
    input wire seal_abort,

    output wire detail_valid,
    input wire detail_ready,
    output wire [ID_W-1:0] detail_id,
    output wire [NS_W-1:0] detail_namespace,
    output wire [ROW_W-1:0] detail_native,
    output wire [ROW_W-1:0] detail_statement,
    output wire signed [POS_W:0] detail_position_delta,
    output wire signed [CASH_W:0] detail_cash_delta,
    output wire [3:0] detail_diff,
    output wire detail_last,

    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output wire [REV_W-1:0] done_revision,
    output logic [3:0] done_status,
    output wire [NAMESPACES-1:0] done_seen,
    output wire [NAMESPACES-1:0] done_discrepant,
    output wire close_authorized
);
    localparam integer INDEX_W=NAMESPACES>1 ? $clog2(NAMESPACES) : 1;
    localparam logic [3:0] EXACT=0,BAD_ID=1,STALE_REQUEST=2,NOT_QUIET=3,
                           FORMAT=4,INCOMPLETE=5,ABORTED=6,CHANGED=7,
                           REV_EXHAUSTED=8,DISCREPANCY=9;
    typedef enum logic [1:0] {IDLE,COLLECT,EMIT,REPORT} phase_t;
    phase_t phase;
    logic [ID_W-1:0] id,last_id;
    logic [REV_W-1:0] revision;
    logic [NAMESPACES-1:0] seen,discrepant;
    logic [INDEX_W-1:0] cursor;
    logic poisoned,changed;
    logic [NAMESPACES*16-1:0] snapshot_epochs;
    logic [NAMESPACES*POS_W-1:0] snapshot_positions;
    logic [NAMESPACES*CASH_W-1:0] snapshot_cash;
    logic [NAMESPACES*COUNT_W-1:0] snapshot_open;
    logic [ROW_W-1:0] statements [0:NAMESPACES-1];

    wire request_fire=request_valid && request_ready;
    wire row_fire=row_valid && row_ready;
    wire seal_fire=seal_valid && seal_ready;
    wire detail_fire=detail_valid && detail_ready;
    wire authoritative=ledger_quiescent && ledger_revision==revision;
    wire ledger_changed=changed || !authoritative;
    wire valid_namespace=int'(row_namespace)<NAMESPACES;
    wire [INDEX_W-1:0] row_index=valid_namespace ? INDEX_W'(row_namespace) : '0;
    wire valid_row=row_id==id && valid_namespace && !seen[row_index];
    wire [15:0] native_epoch,statement_epoch;
    wire signed [POS_W-1:0] native_position,statement_position;
    wire signed [CASH_W-1:0] native_cash,statement_cash;
    wire [COUNT_W-1:0] native_open,statement_open;

    assign request_ready=!rst && phase==IDLE;
    assign seal_ready=!rst && phase==COLLECT;
    assign row_ready=seal_ready && !seal_valid;
    assign detail_valid=!rst && phase==EMIT;
    assign detail_id=id;
    assign detail_namespace=NS_W'(cursor);
    assign native_epoch=snapshot_epochs[16*cursor+:16];
    assign native_position=snapshot_positions[POS_W*cursor+:POS_W];
    assign native_cash=snapshot_cash[CASH_W*cursor+:CASH_W];
    assign native_open=snapshot_open[COUNT_W*cursor+:COUNT_W];
    assign detail_native={native_epoch,native_position,native_cash,native_open};
    assign detail_statement=statements[cursor];
    assign {statement_epoch,statement_position,statement_cash,statement_open}=detail_statement;
    assign detail_position_delta=$signed({statement_position[POS_W-1],statement_position})-
                                 $signed({native_position[POS_W-1],native_position});
    assign detail_cash_delta=$signed({statement_cash[CASH_W-1],statement_cash})-
                             $signed({native_cash[CASH_W-1],native_cash});
    assign detail_diff={statement_epoch!=native_epoch,statement_position!=native_position,
                        statement_cash!=native_cash,statement_open!=native_open};
    assign detail_last=cursor==INDEX_W'(NAMESPACES-1);

    assign done_valid=!rst && phase==REPORT;
    assign done_id=id;
    assign done_revision=revision;
    assign done_seen=seen;
    assign done_discrepant=discrepant;
    // A stalled exact verdict remains immutable. Authorization is valid only
    // at its transfer and is suppressed by any later change in native state.
    assign close_authorized=done_valid && done_ready && done_status==EXACT && !ledger_changed;

    always_ff @(posedge clk) begin
        if(rst) begin
            phase<=IDLE;
            {id,last_id,revision,seen,discrepant,cursor,poisoned,changed,done_status}<='0;
            {snapshot_epochs,snapshot_positions,snapshot_cash,snapshot_open}<='0;
        end else begin
            if(phase!=IDLE && !authoritative)
                changed<=1;
            case(phase)
                IDLE: if(request_fire) begin
                    id<=request_id;
                    revision<=ledger_revision;
                    {seen,discrepant,cursor,poisoned,changed}<='0;
                    phase<=REPORT;
                    if(request_id==0 || request_id<=last_id)
                        done_status<=BAD_ID;
                    else begin
                        last_id<=request_id;
                        if(request_revision!=ledger_revision)
                            done_status<=STALE_REQUEST;
                        else if(&ledger_revision)
                            done_status<=REV_EXHAUSTED;
                        else if(!ledger_quiescent)
                            done_status<=NOT_QUIET;
                        else begin
                            {snapshot_epochs,snapshot_positions,snapshot_cash,snapshot_open}<=
                                {ledger_epochs,ledger_positions,ledger_cash,ledger_open};
                            phase<=COLLECT;
                        end
                    end
                end
                COLLECT: if(seal_fire) begin
                    phase<=REPORT;
                    if(seal_id!=id)
                        done_status<=FORMAT;
                    else if(seal_abort)
                        done_status<=ABORTED;
                    else if(poisoned)
                        done_status<=FORMAT;
                    else if(!(&seen))
                        done_status<=INCOMPLETE;
                    else
                        phase<=EMIT;
                end else if(row_fire) begin
                    if(valid_row) begin
                        seen[row_index]<=1;
                        statements[row_index]<={row_epoch,row_position,row_cash,row_open};
                    end else
                        poisoned<=1;
                end
                EMIT: if(detail_fire) begin
                    discrepant[cursor]<=|detail_diff;
                    if(detail_last) begin
                        phase<=REPORT;
                        if(ledger_changed)
                            done_status<=CHANGED;
                        else if((|discrepant) || (|detail_diff))
                            done_status<=DISCREPANCY;
                        else
                            done_status<=EXACT;
                    end else
                        cursor<=cursor+1'b1;
                end
                REPORT: if(done_ready)
                    phase<=IDLE;
            endcase
        end
    end

`ifdef FORMAL_CLOSE
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(int'(cursor)<NAMESPACES);
            assert(!(row_ready && seal_valid));
            assert(!detail_valid || (&seen && !poisoned));
            assert(!close_authorized || (done_valid && done_ready && done_status==EXACT && (&seen) &&
                   discrepant=='0 && ledger_quiescent && done_revision==ledger_revision && !changed));
            if($past(detail_valid && !detail_ready))
                assert(detail_valid && $stable({detail_id,detail_namespace,detail_native,detail_statement,
                    detail_position_delta,detail_cash_delta,detail_diff,detail_last}));
            if($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_id,done_revision,done_status,done_seen,done_discrepant}));
            if($past(detail_fire && !detail_last))
                assert(detail_valid && detail_namespace==$past(detail_namespace)+1'b1);
            if($past(row_fire && !valid_row))
                assert(seen==$past(seen) && poisoned);
            if($past(phase!=IDLE && ledger_changed))
                assert(!close_authorized);
            if($past(seal_fire && seal_id==id && !seal_abort && !poisoned && !(&seen)))
                assert(done_valid && done_status==INCOMPLETE);
            cover(close_authorized);
            cover(done_valid && done_ready && done_status==EXACT && !close_authorized);
            cover(done_valid && done_status==DISCREPANCY);
            cover(done_valid && done_status==CHANGED);
            cover(done_valid && done_status==FORMAT);
        end
    end
`endif
endmodule

`default_nettype wire
