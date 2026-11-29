`timescale 1ns/1ps
`default_nettype none
`include "reserve_codes.svh"

// Common cut for a mask of existing continuous books. Native snapshot and
// staging commands retain their ordinary per-bank sequence ownership.
module reserve_cohort_checkpoint #(
    parameter integer BANKS=3, PRICE_LEVELS=12, ORDER_SLOTS=12,
    parameter integer QTY_W=16, OWNER_W=8, TAG_W=16, SEQ_W=16,
    parameter integer CMD_DEPTH=4, EVENT_DEPTH=4,
    parameter integer ID_W=16, REV_W=32,
    localparam integer BANK_W=$clog2(BANKS+1),
    localparam integer PRICE_W=$clog2(PRICE_LEVELS+1),
    localparam integer COUNT_W=$clog2(ORDER_SLOTS+1),
    localparam integer SUM_W=QTY_W+COUNT_W,
    localparam integer COMMAND_W=8+COUNT_W+PRICE_W+3*QTY_W+OWNER_W,
    localparam integer RESULT_W=11+2*COUNT_W+PRICE_W+5*QTY_W+OWNER_W+2*SUM_W,
    localparam integer ROW_W=COUNT_W+1+PRICE_W+3*QTY_W+OWNER_W,
    localparam integer TOTAL_W=$clog2(BANKS*ORDER_SLOTS+1)
) (
    input wire clk, rst,
    input wire s_valid,
    output wire s_ready,
    input wire [BANK_W-1:0] s_bank,
    input wire [TAG_W-1:0] s_tag,
    input wire [COMMAND_W-1:0] s_command,
    output wire m_valid,
    input wire m_ready,
    output wire [BANK_W-1:0] m_bank,
    output wire [TAG_W-1:0] m_tag,
    output wire [SEQ_W-1:0] m_command_sequence, m_event_sequence,
    output wire [COUNT_W-1:0] m_order_id,
    output wire [RESULT_W-1:0] m_result,

    input wire start_valid,
    output wire start_ready,
    input wire start_restore,
    input wire [ID_W-1:0] start_id,
    input wire [BANKS-1:0] start_mask,
    input wire [BANKS*REV_W-1:0] start_revisions,
    output wire [BANKS-1:0] frozen,
    output wire [BANKS*REV_W-1:0] revisions,

    input wire image_valid,
    output wire image_ready,
    input wire [ID_W-1:0] image_id,
    input wire [1:0] image_kind,
    input wire [BANK_W-1:0] image_bank,
    input wire [COUNT_W-1:0] image_index,
    input wire [REV_W-1:0] image_revision,
    input wire [ROW_W-1:0] image_row,
    input wire [31:0] image_crc,

    output wire export_valid,
    input wire export_ready,
    output wire [ID_W-1:0] export_id,
    output wire [1:0] export_kind,
    output wire [BANK_W-1:0] export_bank,
    output wire [COUNT_W-1:0] export_index,
    output wire [REV_W-1:0] export_revision,
    output wire [ROW_W-1:0] export_row,
    output wire [31:0] export_crc,

    output wire restore_waiting,
    input wire decision_valid,
    output wire decision_ready,
    input wire [ID_W-1:0] decision_id,
    input wire decision_publish,
    output wire atomic_publish,
    output wire [BANKS-1:0] prepared_banks,

    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output wire [BANKS-1:0] done_mask,
    output wire done_restore,
    output logic [3:0] done_status, done_native_reason,
    output logic [BANK_W-1:0] done_bank,
    output logic [TOTAL_W-1:0] done_rows,
    output logic [31:0] done_crc, foreign_records, foreign_decisions,
    output logic [3:0] phase
);
    localparam integer ADDR_W=BANKS>1 ? $clog2(BANKS) : 1;
    localparam integer SLOT_W=ORDER_SLOTS>1 ? $clog2(ORDER_SLOTS) : 1;
    localparam integer INGRESS_W=BANK_W+TAG_W+COMMAND_W;
    localparam integer HOST_COUNT_W=$clog2(CMD_DEPTH+EVENT_DEPTH+5);
    localparam integer CRC_BYTES=(2+BANK_W+COUNT_W+REV_W+ROW_W+7)/8;
    localparam logic [BANK_W-1:0] END_BANK=BANK_W'(BANKS);
    localparam logic [1:0] BANK_HEADER=0, ROW=1, SEAL=2;
    localparam logic [1:0] SNAPSHOT=0, BEGIN_STAGE=1, LOAD_ROW=2;
    localparam logic [3:0] IDLE=0, UPLOAD=1, DRAIN=2, ISSUE=3, REPLY=4, EXPORTING=5,
                           PREPARED=6, DISCARD=7, REPORT=8;
    localparam logic [3:0] OK=0, BAD_ID=1, BAD_MASK=2, BAD_IMAGE=3, BAD_CRC=4,
                           WRONG_REVISION=5, NATIVE_REJECT=6, NATIVE_PROTOCOL=7, CANCELED=8;
    typedef struct packed {
        logic [3:0] kind;
        logic last, side;
        logic [COUNT_W-1:0] maker;
        logic [PRICE_W-1:0] price;
        logic [QTY_W-1:0] quantity, remaining, total, visible, peak;
        logic [OWNER_W-1:0] owner;
        logic refill;
        logic [SUM_W-1:0] level_total, level_visible;
        logic [COUNT_W-1:0] count;
        logic [3:0] reason;
    } result_t;
    result_t reply;
    assign reply=m_result;

    logic [ID_W-1:0] greatest,identity;
    logic restoring,sealed,header_pending,bad_reply;
    logic [BANKS-1:0] mask,owned;
    logic [BANKS*REV_W-1:0] wanted_revisions;
    logic [BANK_W-1:0] work_bank;
    logic [COUNT_W-1:0] row_index;
    logic [1:0] operation;
    logic [31:0] crc;
    logic [SEQ_W-1:0] expected_sequence;
    logic [REV_W-1:0] source_revision [0:BANKS-1];
    logic [COUNT_W-1:0] row_count [0:BANKS-1];
    logic [ROW_W-1:0] archive [0:BANKS-1][0:ORDER_SLOTS-1];

    wire [BANKS-1:0] all_drained,revision_matches,cohort_open;
    wire [SEQ_W-1:0] next_command [0:BANKS-1];
    wire [BANKS-1:0] request_publish,request_discard;
    wire discard_fire;
    wire [1:0] arb_ready;
    wire host_queued,host_queue_ready,native_valid,native_ready,native_result_valid,native_result_ready;
    wire [INGRESS_W-1:0] regular,muxed;
    wire [BANK_W-1:0] native_bank;
    wire [TAG_W-1:0] native_tag;
    wire [COMMAND_W-1:0] native_command;
    assign {native_bank,native_tag,native_command}=muxed;

    function automatic logic [BANK_W-1:0] bank_at(
        input logic [BANKS-1:0] selection,input logic [BANK_W-1:0] first
    );
        begin
            bank_at=END_BANK;
            for (integer n=BANKS-1; n>=0; n--)
                if (selection[n] && BANK_W'(n)>=first) bank_at=BANK_W'(n);
        end
    endfunction
    function automatic logic [31:0] crc_record(
        input logic [31:0] prior,input logic [1:0] kind,input logic [BANK_W-1:0] bank,
        input logic [COUNT_W-1:0] index,input logic [REV_W-1:0] version,
        input logic [ROW_W-1:0] row
    );
        logic [CRC_BYTES*8-1:0] bytes;
        logic [31:0] result;
        begin
            bytes=(CRC_BYTES*8)'({kind,bank,index,version,row});
            result=prior;
            for (integer octet=0; octet<CRC_BYTES; octet++) begin
                result=result^{24'd0,bytes[octet*8+:8]};
                for (integer bitnum=0; bitnum<8; bitnum++)
                    result=(result>>1)^(result[0] ? 32'hedb88320 : 32'd0);
            end
            crc_record=result;
        end
    endfunction
    function automatic logic [31:0] inc(input logic [31:0] value);
        inc=(&value) ? value : value+1'b1;
    endfunction

    wire start_fire=start_valid && start_ready;
    wire valid_start=start_id>greatest && (|start_mask);
    wire fence_now=start_fire && valid_start && !start_restore;
    wire [BANKS-1:0] block_now=frozen | (fence_now ? start_mask : BANKS'(0));
    wire host_known=s_bank<END_BANK;
    wire [ADDR_W-1:0] host_address=host_known ? ADDR_W'(s_bank) : '0;
    wire host_allowed=!host_known || !block_now[host_address];
    wire host_fire=s_valid && s_ready;
    wire work_known=work_bank<END_BANK;
    wire [ADDR_W-1:0] work_address=work_known ? ADDR_W'(work_bank) : '0;
    wire [BANK_W-1:0] next_bank=bank_at(mask,work_bank+1'b1);
    wire internal_owner=phase==REPLY && m_bank==work_bank;
    wire response_fire=internal_owner && native_result_valid && !rst;
    wire ordinary_end=m_valid && m_ready && reply.last;
    wire identity_match=m_tag==TAG_W'(identity) && m_command_sequence==expected_sequence;
    wire native_reject=identity_match && reply.kind==`RM_EV_REJECT && reply.last && reply.reason!=0;
    wire clean_shape=reply.quantity==0 && reply.remaining==0 && !reply.refill &&
                     reply.level_total==0 && reply.level_visible==0;
    wire snapshot_match=identity_match && m_order_id==0 && reply.kind==`RM_EV_SNAPSHOT &&
                        reply.reason==0 && clean_shape && reply.count==row_index;
    wire import_match=identity_match && reply.kind==`RM_EV_IMPORT &&
                      reply.reason==0 && clean_shape && reply.last;
    wire [ROW_W-1:0] snapshot_row={reply.maker,reply.side,reply.price,reply.total,
                                  reply.visible,reply.peak,reply.owner};

    wire input_fire=image_valid && image_ready;
    wire input_ours=input_fire && image_id==identity;
    wire input_seal=!work_known && image_kind==SEAL && image_bank==0 &&
                    image_index==0 && image_revision==0 && image_row==0;
    wire input_header=work_known && header_pending && image_kind==BANK_HEADER &&
                      image_bank==work_bank && image_index<=COUNT_W'(ORDER_SLOTS) &&
                      image_row==0 && image_crc==0;
    wire input_row=work_known && !header_pending && image_kind==ROW &&
                   image_bank==work_bank && image_index==row_index && image_revision==0 && image_crc==0;
    wire output_fire=export_valid && export_ready;
    wire decision_fire=decision_valid && decision_ready;
    wire own_decision=decision_fire && decision_id==identity;

    logic [COMMAND_W-1:0] internal_command;
    wire [COUNT_W-1:0] entry_id;
    wire entry_side;
    wire [PRICE_W-1:0] entry_price;
    wire [QTY_W-1:0] entry_total,entry_visible,entry_peak;
    wire [OWNER_W-1:0] entry_owner;
    wire [ROW_W-1:0] selected_row=archive[work_address][SLOT_W'(row_index)];
    assign {entry_id,entry_side,entry_price,entry_total,entry_visible,entry_peak,entry_owner}=selected_row;
    wire row_echo=m_order_id==entry_id && reply.count==row_index+1'b1 &&
                  snapshot_row==selected_row;
    always_comb begin
        internal_command={`RM_SNAPSHOT,(COMMAND_W-3)'(0)};
        case (operation)
            BEGIN_STAGE: internal_command={
                `RM_IMPORT,`RM_IMPORT_BEGIN,3'd0,row_count[work_address],(PRICE_W+3*QTY_W+OWNER_W)'(0)
            };
            LOAD_ROW: internal_command={
                `RM_IMPORT,`RM_IMPORT_ROW,2'd0,entry_side,entry_id,entry_price,
                entry_total,entry_peak,entry_visible,entry_owner
            };
            default: ;
        endcase
    end

    assign frozen=sealed ? mask : '0;
    assign start_ready=!rst && phase==IDLE;
    assign image_ready=!rst && phase==UPLOAD;
    assign export_valid=!rst && phase==EXPORTING;
    assign export_id=identity;
    assign export_kind=!work_known ? SEAL : header_pending ? BANK_HEADER : ROW;
    assign export_bank=work_known ? work_bank : '0;
    assign export_index=!work_known ? '0 : header_pending ? row_count[work_address] : row_index;
    assign export_revision=work_known && header_pending ? source_revision[work_address] : '0;
    assign export_row=work_known && !header_pending ? selected_row : '0;
    assign export_crc=work_known ? '0 : ~crc;
    assign restore_waiting=!rst && phase==PREPARED;
    assign decision_ready=restore_waiting;
    assign request_publish=own_decision && decision_publish && owned==mask ? mask : '0;
    assign request_discard=phase==DISCARD ? owned : '0;
    assign done_valid=!rst && phase==REPORT;
    assign {done_id,done_mask,done_restore}={identity,mask,restoring};

    assign s_ready=host_allowed && host_queue_ready;
    assign m_valid=native_result_valid && !internal_owner;
    assign native_result_ready=internal_owner || m_ready;
    matching_fifo #(.WIDTH(INGRESS_W),.DEPTH(1)) retained_host (
        .clk,.rst,.s_valid(s_valid && host_allowed),.s_ready(host_queue_ready),
        .s_payload({s_bank,s_tag,s_command}),.m_valid(host_queued),.m_ready(arb_ready[0]),.m_payload(regular)
    );
    matching_arbiter #(.PORTS(2),.WIDTH(INGRESS_W)) native_commands (
        .clk,.rst,.s_valid({phase==ISSUE,host_queued}),.s_ready(arb_ready),
        .s_payload({work_bank,TAG_W'(identity),internal_command,regular}),
        .m_valid(native_valid),.m_ready(native_ready),.m_payload(muxed)
    );
    reserve_matching_core #(
        .BANKS(BANKS),.PRICE_LEVELS(PRICE_LEVELS),.ORDER_SLOTS(ORDER_SLOTS),.QTY_W(QTY_W),
        .OWNER_W(OWNER_W),.TAG_W(TAG_W),.SEQ_W(SEQ_W),.CMD_DEPTH(CMD_DEPTH),.EVENT_DEPTH(EVENT_DEPTH)
    ) native_book (
        .clk,.rst,.s_valid(native_valid),.s_ready(native_ready),.s_bank(native_bank),
        .s_tag(native_tag),.s_command(native_command),.m_valid(native_result_valid),.m_ready(native_result_ready),
        .m_bank,.m_tag,.m_command_sequence,.m_event_sequence,.m_order_id,.m_result,
        .publish_mask(request_publish),.discard_mask(request_discard),.cohort_ready(prepared_banks),
        .cohort_open,.publish_fire(atomic_publish),.discard_fire
    );

    for (genvar bank=0; bank<BANKS; bank++) begin : scope
        localparam logic [BANK_W-1:0] KEY=BANK_W'(bank);
        logic [REV_W-1:0] revision;
        logic [SEQ_W-1:0] command_number;
        logic [HOST_COUNT_W-1:0] owed;
        wire accepted=host_fire && s_bank==KEY;
        wire retired=ordinary_end && m_bank==KEY;
        wire [2:0] opcode=s_command[COMMAND_W-1-:3];
        wire mutable=opcode!=`RM_SNAPSHOT && opcode!=`RM_LEVEL && opcode!=`RM_ORDER;
        assign revisions[bank*REV_W+:REV_W]=revision;
        assign next_command[bank]=command_number;
        assign all_drained[bank]=owed==0;
        assign revision_matches[bank]=!(&revision) && revision==wanted_revisions[bank*REV_W+:REV_W];
        always_ff @(posedge clk) begin
            if (rst)
                {revision,command_number,owed} <= '0;
            else begin
                case ({accepted,retired})
                    2'b10: owed <= owed+1'b1;
                    2'b01: owed <= owed-1'b1;
                    default: ;
                endcase
                if (native_valid && native_ready && native_bank==KEY)
                    command_number <= command_number+1'b1;
                if (((accepted && mutable) || (atomic_publish && mask[bank])) && !(&revision))
                    revision <= revision+1'b1;
            end
        end
    end

    task automatic finish(input logic [3:0] status);
        begin
            done_status <= status;
            done_bank <= work_bank;
            phase <= (restoring && (|owned)) ? DISCARD : REPORT;
        end
    endtask

    task automatic native_failure(input logic [3:0] status);
        begin
            // DRAIN excludes earlier manual stages. A malformed BEGIN
            // receipt can still correspond to a physical stage we own.
            if (operation==BEGIN_STAGE && cohort_open[work_address]) begin
                owned[work_address] <= 1;
                phase <= DISCARD;
            end else
                phase <= restoring && (|owned) ? DISCARD : REPORT;
            done_bank <= work_bank;
            done_native_reason <= reply.reason;
            done_status <= status;
        end
    endtask

    task automatic completed_bank;
        begin
            row_index <= 0;
            work_bank <= next_bank;
            if (next_bank==END_BANK) begin
                if (restoring)
                    phase <= PREPARED;
                else begin
                    work_bank <= bank_at(mask,0);
                    header_pending <= 1;
                    phase <= EXPORTING;
                end
            end else begin
                operation <= restoring ? BEGIN_STAGE : SNAPSHOT;
                phase <= ISSUE;
            end
        end
    endtask

    always_ff @(posedge clk) begin
        if (input_ours && input_row)
            archive[work_address][SLOT_W'(row_index)] <= image_row;
        else if (response_fire && operation==SNAPSHOT && snapshot_match && !reply.last &&
                 row_index<COUNT_W'(ORDER_SLOTS))
            archive[work_address][SLOT_W'(row_index)] <= snapshot_row;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {greatest,identity,restoring,sealed,mask,owned,wanted_revisions} <= '0;
            {work_bank,row_index,operation,header_pending,bad_reply,expected_sequence} <= '0;
            {done_status,done_native_reason,done_bank,done_rows,done_crc,foreign_records,foreign_decisions} <= '0;
            crc <= '1;
        end else begin
            if (input_fire && !input_ours)
                foreign_records <= inc(foreign_records);
            if (decision_fire && !own_decision)
                foreign_decisions <= inc(foreign_decisions);
            case (phase)
                IDLE: if (start_fire) begin
                    {identity,mask,restoring,wanted_revisions} <= {start_id,start_mask,start_restore,start_revisions};
                    {done_rows,done_crc,done_native_reason,done_bank,owned,row_index,bad_reply} <= '0;
                    crc <= '1;
                    if (start_id<=greatest) begin
                        done_status <= BAD_ID;
                        phase <= REPORT;
                    end else begin
                        greatest <= start_id;
                        if (!(|start_mask)) begin
                            done_status <= BAD_MASK;
                            phase <= REPORT;
                        end else begin
                            work_bank <= bank_at(start_mask,0);
                            header_pending <= 1;
                            sealed <= !start_restore;
                            phase <= start_restore ? UPLOAD : DRAIN;
                        end
                    end
                end
                UPLOAD: if (input_ours) begin
                    if (input_header) begin
                        row_count[work_address] <= image_index;
                        source_revision[work_address] <= image_revision;
                        crc <= crc_record(crc,image_kind,image_bank,image_index,image_revision,image_row);
                        if (image_index==0)
                            work_bank <= next_bank;
                        else
                            header_pending <= 0;
                    end else if (input_row) begin
                        crc <= crc_record(crc,image_kind,image_bank,image_index,0,image_row);
                        done_rows <= done_rows+1'b1;
                        if (row_index+1'b1==row_count[work_address]) begin
                            row_index <= 0;
                            work_bank <= next_bank;
                            header_pending <= 1;
                        end else
                            row_index <= row_index+1'b1;
                    end else if (input_seal) begin
                        done_crc <= ~crc;
                        if (image_crc==~crc) begin
                            work_bank <= bank_at(mask,0);
                            sealed <= 1;
                            phase <= DRAIN;
                        end else
                            finish(BAD_CRC);
                    end else
                        finish(BAD_IMAGE);
                end
                DRAIN: if ((mask & ~all_drained)==0) begin
                    if (restoring && (mask & ~revision_matches)!=0) begin
                        done_status <= WRONG_REVISION;
                        done_bank <= bank_at(mask & ~revision_matches,0);
                        phase <= REPORT;
                    end else if (restoring && (mask & cohort_open)!=0) begin
                        done_native_reason <= `RM_ERR_IMPORT;
                        done_bank <= bank_at(mask & cohort_open,0);
                        done_status <= NATIVE_REJECT;
                        phase <= REPORT;
                    end else begin
                        operation <= restoring ? BEGIN_STAGE : SNAPSHOT;
                        phase <= ISSUE;
                    end
                end
                ISSUE: if (arb_ready[1]) begin
                    expected_sequence <= next_command[work_address];
                    bad_reply <= 0;
                    phase <= REPLY;
                end
                REPLY: if (response_fire) begin
                    if (!reply.last && operation!=SNAPSHOT) begin
                        // Native BEGIN and ROW each produce a single result.
                        native_failure(NATIVE_PROTOCOL);
                    end else if (!reply.last) begin
                        if (snapshot_match && row_index<COUNT_W'(ORDER_SLOTS)) begin
                            row_index <= row_index+1'b1;
                            done_rows <= done_rows+1'b1;
                        end else
                            bad_reply <= 1;
                    end else if (operation==SNAPSHOT && snapshot_match && !bad_reply) begin
                        row_count[work_address] <= row_index;
                        source_revision[work_address] <= revisions[work_address*REV_W+:REV_W];
                        completed_bank();
                    end else if (operation==BEGIN_STAGE && import_match && !bad_reply &&
                                 reply.count==0 && m_order_id==row_count[work_address]) begin
                        owned[work_address] <= 1;
                        if (row_count[work_address]==0)
                            completed_bank();
                        else begin
                            operation <= LOAD_ROW;
                            phase <= ISSUE;
                        end
                    end else if (operation==LOAD_ROW && import_match && !bad_reply && row_echo) begin
                        if (row_index+1'b1==row_count[work_address])
                            completed_bank();
                        else begin
                            row_index <= row_index+1'b1;
                            phase <= ISSUE;
                        end
                    end else begin
                        native_failure(native_reject && !bad_reply ? NATIVE_REJECT : NATIVE_PROTOCOL);
                    end
                end
                EXPORTING: if (output_fire) begin
                    if (!work_known) begin
                        done_crc <= ~crc;
                        finish(OK);
                    end else begin
                        crc <= crc_record(crc,export_kind,export_bank,export_index,export_revision,export_row);
                        if (header_pending && row_count[work_address]!=0)
                            header_pending <= 0;
                        else if (header_pending || row_index+1'b1==row_count[work_address]) begin
                            header_pending <= 1;
                            work_bank <= next_bank;
                            row_index <= 0;
                        end else
                            row_index <= row_index+1'b1;
                    end
                end
                PREPARED: if (own_decision) begin
                    if (atomic_publish) begin
                        owned <= '0;
                        done_status <= OK;
                        done_bank <= END_BANK;
                        phase <= REPORT;
                    end else
                        finish(decision_publish ? NATIVE_PROTOCOL : CANCELED);
                end
                DISCARD: if (discard_fire) begin
                    owned <= '0;
                    phase <= REPORT;
                end
                REPORT: if (done_ready) begin
                    sealed <= 0;
                    phase <= IDLE;
                end
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_COHORT
    logic initialized=0, sealed_restore;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (rst || start_fire)
            sealed_restore <= 0;
        else if (input_ours && input_seal && image_crc==~crc)
            sealed_restore <= 1;

        if (initialized && !rst && !$past(rst)) begin
            if ($past(export_valid && !export_ready)) begin
                assert(export_valid);
                assert($stable({export_id,export_kind,export_bank,export_index,export_revision,
                                export_row,export_crc}));
            end
            if ($past(done_valid && !done_ready)) begin
                assert(done_valid);
                assert($stable({done_id,done_mask,done_restore,done_status,done_native_reason,
                                done_bank,done_rows,done_crc}));
            end
            if (s_valid && s_ready && host_known)
                assert(!block_now[host_address]);
            if (phase==ISSUE || phase==REPLY || phase==PREPARED)
                assert(frozen==mask && mask!=0 && (mask & ~all_drained)==0);
            if (atomic_publish) begin
                assert(sealed_restore && restoring && phase==PREPARED && own_decision);
                assert(request_publish==mask && (prepared_banks & mask)==mask && owned==mask);
                assert((revision_matches & mask)==mask);
            end
            if (discard_fire)
                assert(!atomic_publish && (request_discard & ~owned)==0);
            if ($past(atomic_publish)) begin
                assert(done_valid && done_status==OK);
                for (integer i=0;i<BANKS;i++)
                    if ($past(mask[i]))
                        assert(revisions[i*REV_W+:REV_W]==$past(revisions[i*REV_W+:REV_W])+1'b1);
            end
            cover(atomic_publish && (&mask));
            cover(discard_fire && (&request_discard));
            cover(export_valid && export_kind==SEAL && (&mask));
            cover(done_valid && done_status==BAD_CRC);
        end
    end
`endif
endmodule

`default_nettype wire
