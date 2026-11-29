`timescale 1ns/1ps
`default_nettype none
`include "market_codes.svh"

// Freeze a native order image, capture its bounded exact suffix and certify a cut.
module market_handover #(
    parameter integer BANKS=2,
    parameter integer LEVELS=16,
    parameter integer SLOTS=16,
    parameter integer QTY_W=12,
    parameter integer SEQ_W=16,
    parameter integer EPOCH_W=8,
    parameter integer GEN_W=24,
    parameter integer RUN_W=32,
    parameter integer TAIL_DEPTH=16,
    localparam integer BANK_W=$clog2(BANKS+1),
    localparam integer PRICE_W=$clog2(LEVELS+1),
    localparam integer ID_W=$clog2(SLOTS+1),
    localparam integer ROW_W=2+PRICE_W+QTY_W,
    localparam integer IMAGE_W=SLOTS*ROW_W,
    localparam integer DELTA_W=5+SEQ_W+2*ID_W+PRICE_W+QTY_W,
    localparam integer COUNT_W=$clog2(TAIL_DEPTH+1)
) (
    input wire clk, rst,
    input wire [RUN_W-1:0] run_identity,
    input wire [BANKS-1:0] book_live,
    input wire [BANKS*EPOCH_W-1:0] book_epochs,
    input wire [BANKS*SEQ_W-1:0] book_next,
    input wire [BANKS*IMAGE_W-1:0] book_rows,
    input wire x_valid,
    input wire [BANK_W-1:0] x_bank,
    input wire [EPOCH_W-1:0] x_epoch,
    input wire [SEQ_W-1:0] x_sequence,
    input wire [3:0] x_op,
    input wire [ID_W-1:0] x_id, x_new_id,
    input wire x_side,
    input wire [PRICE_W-1:0] x_price,
    input wire [QTY_W-1:0] x_quantity,

    input wire begin_valid,
    output wire begin_ready,
    input wire [31:0] begin_identity,
    input wire [BANK_W-1:0] begin_bank,
    input wire [RUN_W-1:0] begin_run,
    input wire [EPOCH_W-1:0] begin_epoch,
    input wire [GEN_W-1:0] begin_generation,
    input wire seal_valid,
    output wire seal_ready,
    input wire [31:0] seal_identity,
    input wire seal_abort,

    output wire m_valid,
    input wire m_ready,
    output wire [1:0] m_kind,
    output wire [3:0] m_status,
    output logic [31:0] m_identity,
    output logic [BANK_W-1:0] m_bank,
    output logic [RUN_W-1:0] m_run,
    output logic [EPOCH_W-1:0] m_epoch,
    output logic [GEN_W-1:0] m_generation,
    output wire [SEQ_W-1:0] m_sequence,
    output wire [ID_W-1:0] m_index,
    output wire [ROW_W-1:0] m_row,
    output wire [DELTA_W-1:0] m_delta,
    output wire [COUNT_W-1:0] m_delta_count,
    output wire [31:0] m_base_crc,m_tail_crc,m_cut_crc,
    output wire [BANKS*GEN_W-1:0] generations,
    output wire [BANKS-1:0] available_books,
    output logic [31:0] foreign_seals
);
    localparam integer BANK_INDEX_W=BANKS>1 ? $clog2(BANKS) : 1;
    localparam integer ROW_INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer TAIL_INDEX_W=TAIL_DEPTH>1 ? $clog2(TAIL_DEPTH) : 1;
    localparam logic [3:0] OK=0, BAD_BANK=1, BAD_ID=2, WRONG_RUN=3, UNAVAILABLE=4,
                           STALE_CONTEXT=5, LOST_TAIL=6, FULL=7, CANCELLED=8;
    localparam logic [1:0] HEADER=0, ROW=1, DELTA=2, DONE=3;
    typedef enum logic [2:0] {IDLE, OFFER_HEADER, OFFER_ROWS, WAIT_SEAL, OFFER_TAIL, OFFER_DONE} phase_t;

    logic [RUN_W-1:0] active_run;
    logic [31:0] highest_identity;
    logic [GEN_W-1:0] generation [0:BANKS-1];
    logic [BANKS-1:0] generation_full;
    logic [BANK_INDEX_W-1:0] bank;
    logic [SEQ_W-1:0] first_sequence, next_seen;
    logic [IMAGE_W-1:0] base_rows, cut_rows;
    logic [DELTA_W-1:0] tail [0:TAIL_DEPTH-1];
    logic [COUNT_W-1:0] tail_used, tail_index;
    logic [ROW_INDEX_W-1:0] row_index, hash_index;
    logic [31:0] base_crc, tail_crc, cut_crc;
    logic recording, verifying, cut_checked, hashing, hashed;
    logic [3:0] status, start_status, record_status;
    phase_t phase;

    wire begin_key=int'(begin_bank)<BANKS;
    wire [BANK_INDEX_W-1:0] begin_index=begin_key ? BANK_INDEX_W'(begin_bank) : '0;
    wire begin_fire=begin_ready && begin_valid;
    wire opening=begin_fire && start_status==OK;
    wire capture=opening || recording;
    wire [BANK_INDEX_W-1:0] capture_bank=opening ? begin_index : bank;
    wire [EPOCH_W-1:0] capture_epoch=opening ? begin_epoch : m_epoch;
    wire [GEN_W-1:0] capture_generation=opening ? begin_generation : m_generation;
    wire [SEQ_W-1:0] begin_sequence=book_next[SEQ_W*begin_index+:SEQ_W];
    wire [SEQ_W-1:0] capture_cursor=opening ? begin_sequence : next_seen;
    wire [COUNT_W-1:0] capture_used=opening ? '0 : tail_used;
    wire local_event=capture && x_valid && x_bank==BANK_W'(capture_bank);
    wire own_seal=seal_valid && seal_ready && seal_identity==m_identity;
    wire append=local_event && record_status==OK;
    wire fail_capture=capture && record_status!=OK;
    wire close_capture=own_seal && record_status==OK;
    wire cut_matches=available_books[bank] &&
        book_epochs[bank*EPOCH_W+:EPOCH_W]==m_epoch && generation[bank]==m_generation;
    wire cursor_matches=book_next[bank*SEQ_W+:SEQ_W]==next_seen;
    wire transfer=m_valid && m_ready;

    for (genvar b=0;b<BANKS;b++) begin : g_generation
        assign generations[b*GEN_W+:GEN_W]=generation[b];
        assign available_books[b]=!rst && active_run!=0 && book_live[b] &&
                                  generation[b]!=0 && !generation_full[b];
        always_ff @(posedge clk) begin
            if (rst) begin
                generation[b]<='0;
                generation_full[b]<=0;
            end else if (x_valid && x_bank==BANK_W'(b) && x_op==`MOP_SNAP_BEGIN) begin
                if (&generation[b])
                    generation_full[b]<=1;
                else
                    generation[b]<=generation[b]+1'b1;
            end
        end
    end

    initial begin
        if (BANKS<1 || LEVELS<1 || SLOTS<1 || TAIL_DEPTH<1 ||
            QTY_W<1 || SEQ_W<1 || EPOCH_W<1 || RUN_W<1 || GEN_W<1)
            $fatal(1,"unsupported handover geometry");
    end

    always @* begin
        start_status=OK;
        if (!begin_key)
            start_status=BAD_BANK;
        else if (begin_identity<=highest_identity)
            start_status=BAD_ID;
        else if (active_run==0 || begin_run!=active_run)
            start_status=WRONG_RUN;
        else if (!available_books[begin_index])
            start_status=UNAVAILABLE;
        else if (book_epochs[begin_index*EPOCH_W+:EPOCH_W]!=begin_epoch ||
                 generation[begin_index]!=begin_generation)
            start_status=STALE_CONTEXT;

        record_status=OK;
        if (own_seal && seal_abort)
            record_status=CANCELLED;
        else if (!available_books[capture_bank] ||
                 book_epochs[capture_bank*EPOCH_W+:EPOCH_W]!=capture_epoch ||
                 generation[capture_bank]!=capture_generation)
            record_status=UNAVAILABLE;
        else if (local_event && (x_epoch!=capture_epoch || x_sequence!=capture_cursor || x_op>`MOP_HEARTBEAT))
            record_status=LOST_TAIL;
        else if (local_event && capture_used==COUNT_W'(TAIL_DEPTH))
            record_status=FULL;
    end

    wire uses_id=x_op<`MOP_HEARTBEAT;
    wire uses_price=x_op==`MOP_ADD || x_op==`MOP_REPLACE;
    wire uses_quantity=x_op==`MOP_ADD || x_op==`MOP_CANCEL ||
                       x_op==`MOP_EXECUTE || x_op==`MOP_REPLACE;
    wire [DELTA_W-1:0] payload={
        x_op,x_sequence,(uses_id ? x_id : ID_W'(0)),
        (x_op==`MOP_REPLACE ? x_new_id : ID_W'(0)),(x_op==`MOP_ADD && x_side),
        (uses_price ? x_price : PRICE_W'(0)),(uses_quantity ? x_quantity : QTY_W'(0))
    };

    assign begin_ready=!rst && phase==IDLE;
    assign seal_ready=!rst && recording;
    assign m_valid=!rst && (phase==OFFER_HEADER || phase==OFFER_ROWS ||
                            phase==OFFER_TAIL || phase==OFFER_DONE);
    assign m_kind=phase==OFFER_HEADER ? HEADER : phase==OFFER_ROWS ? ROW :
                  phase==OFFER_TAIL ? DELTA : DONE;
    assign m_status=phase==OFFER_DONE ? status : OK;
    assign m_sequence=phase==OFFER_HEADER ? first_sequence :
                      phase==OFFER_DONE && status==OK ? next_seen : '0;
    assign m_index=phase==OFFER_ROWS ? ID_W'(row_index) : '0;
    assign m_row=phase==OFFER_ROWS ? base_rows[ROW_W*row_index+:ROW_W] : '0;
    assign m_delta=phase==OFFER_TAIL ? tail[TAIL_INDEX_W'(tail_index)] : '0;
    assign m_delta_count=phase==OFFER_DONE && status==OK ? tail_used : '0;
    assign m_base_crc=phase==OFFER_DONE ? ~base_crc : '0;
    assign m_tail_crc=phase==OFFER_DONE && status==OK ? ~tail_crc : '0;
    assign m_cut_crc=phase==OFFER_DONE && status==OK ? ~cut_crc : '0;

    wire [31:0] next_base_crc,next_tail_crc,next_cut_crc;
    market_handover_crc #(.DATA_W(ROW_W)) base_hash (
        .previous(base_crc), .record(m_row), .next_crc(next_base_crc));
    market_handover_crc #(.DATA_W(DELTA_W)) tail_hash (
        .previous(tail_crc), .record(m_delta), .next_crc(next_tail_crc));
    market_handover_crc #(.DATA_W(ROW_W)) cut_hash (
        .previous(cut_crc), .record(cut_rows[ROW_W*hash_index+:ROW_W]), .next_crc(next_cut_crc));

    always_ff @(posedge clk) begin
        if (append)
            tail[TAIL_INDEX_W'(capture_used)]<=payload;
        if (opening)
            base_rows<=book_rows[IMAGE_W*begin_index+:IMAGE_W];
        if (verifying && cut_matches && cursor_matches)
            cut_rows<=book_rows[IMAGE_W*bank+:IMAGE_W];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            phase<=IDLE;
            {active_run,highest_identity,bank,first_sequence,next_seen,tail_used,tail_index,
             row_index,hash_index,recording,verifying,cut_checked,hashing,hashed,status,
             m_identity,m_bank,m_run,m_epoch,m_generation,foreign_seals}<='0;
            {base_crc,tail_crc,cut_crc}<='1;
        end else begin
            if (active_run==0)
                active_run<=run_identity;
            if (seal_valid && seal_ready && !own_seal && !(&foreign_seals))
                foreign_seals<=foreign_seals+1'b1;

            if (begin_fire) begin
                if (begin_identity>highest_identity)
                    highest_identity<=begin_identity;
                {m_identity,m_bank,m_run,m_epoch,m_generation}<=
                    {begin_identity,begin_bank,begin_run,begin_epoch,begin_generation};
                bank<=begin_index;
                first_sequence<=begin_sequence;
                next_seen<=begin_sequence;
                {row_index,hash_index,tail_used,tail_index,verifying,cut_checked,hashing,hashed}<='0;
                {base_crc,tail_crc,cut_crc}<='1;
                recording<=opening;
                status<=start_status;
            end
            if (append) begin
                tail_used<=capture_used+1'b1;
                next_seen<=capture_cursor+1'b1;
            end
            if (fail_capture || close_capture)
                recording<=0;
            if (fail_capture)
                status<=record_status;
            if (close_capture)
                verifying<=1;
            if (verifying) begin
                verifying<=0;
                if (!cut_matches || !cursor_matches)
                    status<=cut_matches ? LOST_TAIL : UNAVAILABLE;
                else begin
                    cut_checked<=1;
                    hashing<=1;
                end
            end
            if (hashing) begin
                cut_crc<=next_cut_crc;
                if (hash_index==ROW_INDEX_W'(SLOTS-1)) begin
                    hashing<=0;
                    hashed<=1;
                end else
                    hash_index<=hash_index+1'b1;
            end

            case (phase)
                IDLE: if (begin_fire) begin
                    if (opening) phase<=OFFER_HEADER;
                    else phase<=OFFER_DONE;
                end
                OFFER_HEADER: if (transfer)
                    phase<=OFFER_ROWS;
                OFFER_ROWS: if (transfer) begin
                    base_crc<=next_base_crc;
                    if (row_index==ROW_INDEX_W'(SLOTS-1))
                        phase<=WAIT_SEAL;
                    else
                        row_index<=row_index+1'b1;
                end
                WAIT_SEAL: begin
                    if (status!=OK)
                        phase<=OFFER_DONE;
                    else if (cut_checked && tail_index!=tail_used)
                        phase<=OFFER_TAIL;
                    else if (hashed)
                        phase<=OFFER_DONE;
                end
                OFFER_TAIL: if (transfer) begin
                    tail_crc<=next_tail_crc;
                    tail_index<=tail_index+1'b1;
                    if (tail_index+1'b1==tail_used)
                        phase<=WAIT_SEAL;
                end
                OFFER_DONE: if (transfer)
                    phase<=IDLE;
                default: phase<=IDLE;
            endcase
        end
    end
`ifdef FORMAL_HANDOVER
    logic initialized=0;
    always @(posedge clk) begin
        initialized<=1;
        if (!initialized)
            assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            assert(tail_used<=COUNT_W'(TAIL_DEPTH));
            assert(tail_index<=tail_used);
            if ($past(m_valid && !m_ready)) begin
                assert(m_valid);
                assert($stable({m_kind,m_status,m_identity,m_bank,m_run,m_epoch,m_generation,
                                m_sequence,m_index,m_row,m_delta,m_delta_count,
                                m_base_crc,m_tail_crc,m_cut_crc}));
            end
            if ($past(opening))
                assert(base_rows==$past(book_rows[IMAGE_W*begin_index+:IMAGE_W]));
            else
                assert($stable(base_rows));
            if ($past(append))
                assert(next_seen==$past(capture_cursor)+1'b1 &&
                       tail_used==$past(capture_used)+1'b1);
            if ($past(verifying && cut_matches && cursor_matches))
                assert(cut_checked && cut_rows==$past(book_rows[IMAGE_W*bank+:IMAGE_W]));
            else
                assert($stable(cut_rows));
            if (m_valid && m_kind==DELTA)
                assert(cut_checked && !recording && status==OK);
            if (m_valid && m_kind==DONE && m_status==OK)
                assert(hashed && cut_checked && !recording && tail_index==tail_used);
            if (m_valid && m_kind==DONE && m_status!=OK)
                assert(m_delta_count==0 && m_tail_crc==0 && m_cut_crc==0 && tail_index==0);
            cover(m_valid && m_kind==DONE && m_status==OK && tail_used!=0);
            cover(m_valid && m_kind==DONE && m_status==FULL);
            cover(m_valid && m_kind==DONE && m_status==LOST_TAIL);
            cover(m_valid && m_kind==DONE && m_status==CANCELLED);
            cover(opening && append);
            cover(close_capture && append);
        end
    end
`endif
endmodule

`default_nettype wire
