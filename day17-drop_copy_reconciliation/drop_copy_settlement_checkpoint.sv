`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Convert definitive, paired drop-copy fills and busts into namespace
// balances. Lifecycle identity ignores evidence epoch so replay across a
// restart cannot apply an old execution again while its record is retained.
module drop_copy_settlement_checkpoint #(
    parameter integer NAMESPACES=3,
    parameter integer SLOTS=12,
    parameter integer REV_W=32,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(SLOTS+1),
    localparam integer POS_W=25+COUNT_W,
    localparam integer CASH_W=57+COUNT_W,
    localparam integer IMAGE_COUNT_W=$clog2(NAMESPACES+SLOTS+1)
) (
    input wire clk,
    input wire rst,
    input wire s_valid,
    output wire s_ready,
    input wire [NS_W-1:0] s_namespace,
    input wire [3:0] s_status,
    input wire [1:0] s_source,
    input wire [`DC_KEY_W-1:0] s_key,
    input wire [`DC_PAYLOAD_W-1:0] s_expected,s_observed,
    input wire [3:0] s_diff,

    output wire m_valid,
    input wire m_ready,
    output wire [3:0] m_outcome,
    output wire [NS_W-1:0] m_namespace,
    output wire [`DC_KEY_W-1:0] m_key,
    output wire [15:0] m_epoch,
    output wire [1:0] m_state,
    output wire signed [POS_W-1:0] m_position,
    output wire signed [CASH_W-1:0] m_cash,
    output wire [COUNT_W-1:0] m_open,
    output wire [NAMESPACES*POS_W-1:0] position,
    output wire [NAMESPACES*CASH_W-1:0] cash,
    output wire [NAMESPACES*COUNT_W-1:0] open_count,
    output wire [NAMESPACES*16-1:0] active_epochs,
    output wire [COUNT_W-1:0] occupied_count,
    input wire admin_valid,
    output wire admin_ready,
    input wire admin_restore,
    input wire [15:0] admin_tag,
    input wire [REV_W-1:0] admin_expected_revision,
    input wire [31:0] admin_crc,
    output logic [REV_W-1:0] revision,

    input wire load_valid,
    output wire load_ready,
    input wire [15:0] load_tag,
    input wire load_epoch,
    input wire [146:0] load_word,
    input wire load_last,
    input wire abort_valid,
    output wire abort_ready,

    output wire dump_valid,
    input wire dump_ready,
    output wire [15:0] dump_tag,
    output wire dump_epoch,
    output wire [146:0] dump_word,
    output wire dump_last,

    output wire done_valid,
    input wire done_ready,
    output wire [15:0] done_tag,
    output logic [2:0] done_status,
    output logic [REV_W-1:0] done_revision,
    output logic [IMAGE_COUNT_W-1:0] done_words,
    output logic [31:0] done_crc
);
    localparam logic [2:0] OK=0,BAD_TAG=1,STALE=2,BAD_ROW=3,BAD_CRC=4,ABORTED=5,EXHAUSTED=6;
    typedef enum logic [2:0] {IDLE,EXPORT_FENCE,EMIT,IMPORT_ROWS,COMMIT_FENCE,REPORT} phase_t;
    phase_t phase;
    logic active;
    logic [15:0] tag,last_tag;
    logic [REV_W-1:0] expected_revision;
    logic [31:0] expected_crc,crc;
    logic epoch_word;
    logic [COUNT_W-1:0] index;

    localparam integer RESULT_W=96+NS_W+POS_W+CASH_W+COUNT_W;
    wire [1:0] bank_ready,bank_result,checkpoint_ok;
    wire [RESULT_W-1:0] results [0:1];
    wire [NAMESPACES*POS_W-1:0] bank_position [0:1];
    wire [NAMESPACES*CASH_W-1:0] bank_cash [0:1];
    wire [NAMESPACES*COUNT_W-1:0] bank_open [0:1];
    wire [NAMESPACES*16-1:0] bank_epochs [0:1];
    wire [COUNT_W-1:0] bank_occupied [0:1];
    wire [146:0] checkpoint_output [0:1];

    wire admin_take=admin_valid && admin_ready;
    wire valid_tag=admin_tag!=0 && admin_tag>last_tag;
    wire may_begin=valid_tag && admin_expected_revision==revision && (!admin_restore || !(&revision));
    wire clear_scratch=admin_take && admin_restore && may_begin;
    wire fence=phase==EXPORT_FENCE || phase==EMIT || phase==COMMIT_FENCE || admin_take;
    wire drainable=!bank_result[active] || m_ready;
    wire terminal=!epoch_word && index==COUNT_W'(SLOTS-1);
    wire load_shape=load_tag==tag && load_epoch==epoch_word && load_last==terminal;
    wire stage_transfer=load_valid && load_ready && load_shape;

    assign admin_ready=!rst && phase==IDLE;
    assign abort_ready=!rst && phase==IMPORT_ROWS;
    assign load_ready=abort_ready && !abort_valid;
    assign dump_valid=!rst && phase==EMIT;
    assign dump_tag=tag;
    assign dump_epoch=epoch_word;
    assign dump_word=checkpoint_output[active];
    assign dump_last=terminal;
    assign done_valid=!rst && phase==REPORT;
    assign done_tag=tag;

    assign s_ready=!rst && !fence && bank_ready[active];
    assign m_valid=!rst && bank_result[active];
    assign {m_outcome,m_namespace,m_key,m_epoch,m_state,m_position,m_cash,m_open}=results[active];
    assign position=bank_position[active];
    assign cash=bank_cash[active];
    assign open_count=bank_open[active];
    assign active_epochs=bank_epochs[active];
    assign occupied_count=bank_occupied[active];

    for (genvar bank=0;bank<2;bank=bank+1) begin : g_bank
        wire selected=active==1'(bank);
        wire [NAMESPACES*COUNT_W-1:0] unused_deferred_bust_count;
        drop_copy_settlement_core #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS)) ledger (
            .clk,.rst(rst || (clear_scratch && !selected)),
            .s_valid(s_valid && selected && !fence),.s_ready(bank_ready[bank]),
            .s_namespace,.s_status,.s_source,.s_key,.s_expected,.s_observed,.s_diff,
            .m_valid(bank_result[bank]),.m_ready(selected && m_ready),
            .m_outcome(results[bank][RESULT_W-1-:4]),
            .m_namespace(results[bank][RESULT_W-5-:NS_W]),
            .m_key(results[bank][RESULT_W-5-NS_W-:74]),
            .m_epoch(results[bank][RESULT_W-79-NS_W-:16]),
            .m_state(results[bank][RESULT_W-95-NS_W-:2]),
            .m_position(results[bank][COUNT_W+CASH_W+:POS_W]),
            .m_cash(results[bank][COUNT_W+:CASH_W]),
            .m_open(results[bank][0+:COUNT_W]),
            .position(bank_position[bank]),.cash(bank_cash[bank]),.open_count(bank_open[bank]),
            .deferred_bust_count(unused_deferred_bust_count),
            .active_epochs(bank_epochs[bank]),.occupied_count(bank_occupied[bank]),
            .checkpoint_index(index),.checkpoint_epoch(epoch_word),
            .checkpoint_load(!selected && stage_transfer),.checkpoint_input(load_word),
            .checkpoint_output(checkpoint_output[bank]),.checkpoint_ok(checkpoint_ok[bank])
        );
    end

    function automatic logic [31:0] word_crc(input logic [31:0] seed,
                                            input logic [146:0] word);
        logic [31:0] value;
        logic [151:0] data;
        begin
            value=seed;
            data={5'd0,word};
            for (integer byte_index=0;byte_index<19;byte_index=byte_index+1) begin
                value=value ^ {24'd0,data[8*byte_index+:8]};
                for (integer bit_index=0;bit_index<8;bit_index=bit_index+1)
                    value=(value>>1) ^ (value[0] ? 32'hedb88320 : 32'd0);
            end
            word_crc=value;
        end
    endfunction

    wire [31:0] crc_next=word_crc(crc,phase==EMIT ? dump_word : load_word);
    wire relevant_input=s_valid && s_ready && (s_status==`DC_MATCH || s_status==`DC_RESTART);

    task automatic step_index;
        begin
            if (epoch_word && index==COUNT_W'(NAMESPACES-1)) begin
                epoch_word <= 0;
                index <= '0;
            end else
                index <= index+1'b1;
        end
    endtask

    task automatic complete(input logic [2:0] outcome,input logic [REV_W-1:0] outcome_revision);
        begin
            done_status <= outcome;
            done_revision <= outcome_revision;
            phase <= REPORT;
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {active,tag,last_tag,revision,expected_revision,expected_crc,crc,epoch_word,index} <= '0;
            {done_status,done_revision,done_words,done_crc} <= '0;
        end else begin
            if (relevant_input && !(&revision))
                revision <= revision+1'b1;
            case (phase)
                IDLE: if (admin_take) begin
                    tag <= admin_tag;
                    if (valid_tag)
                        last_tag <= admin_tag;
                    {expected_revision,expected_crc} <= {admin_expected_revision,admin_crc};
                    {epoch_word,index} <= {1'b1,{COUNT_W{1'b0}}};
                    crc <= '1;
                    {done_words,done_crc} <= '0;
                    if (!valid_tag)
                        complete(BAD_TAG,revision);
                    else if (admin_expected_revision!=revision)
                        complete(STALE,revision);
                    else if (admin_restore && (&revision))
                        complete(EXHAUSTED,revision);
                    else if (admin_restore)
                        phase <= IMPORT_ROWS;
                    else
                        phase <= EXPORT_FENCE;
                end
                EXPORT_FENCE: if (drainable)
                    phase <= EMIT;
                EMIT: if (dump_ready) begin
                    crc <= crc_next;
                    done_crc <= ~crc_next;
                    done_words <= done_words+1'b1;
                    if (terminal)
                        complete(OK,revision);
                    else
                        step_index();
                end
                IMPORT_ROWS: if (abort_valid) begin
                    complete(ABORTED,revision);
                end else if (load_valid) begin
                    if (!load_shape || !checkpoint_ok[!active]) begin
                        complete(BAD_ROW,revision);
                    end else begin
                        crc <= crc_next;
                        done_crc <= ~crc_next;
                        done_words <= done_words+1'b1;
                        if (terminal) begin
                            if (~crc_next!=expected_crc)
                                complete(BAD_CRC,revision);
                            else
                                phase <= COMMIT_FENCE;
                        end else
                            step_index();
                    end
                end
                COMMIT_FENCE: if (revision!=expected_revision) begin
                    complete(STALE,revision);
                end else if (drainable) begin
                    active <= !active;
                    revision <= revision+1'b1;
                    complete(OK,revision+1'b1);
                end
                REPORT: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_SETTLEMENT_CHECKPOINT
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable(results[active]));
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_tag,done_status,done_revision,done_words,done_crc}));
            if ($past(dump_valid && !dump_ready))
                assert(dump_valid && $stable({dump_tag,dump_epoch,dump_word,dump_last}));
            if (!$stable(active))
                assert($past(phase==COMMIT_FENCE && drainable && revision==expected_revision &&
                             done_words==IMAGE_COUNT_W'(SLOTS+NAMESPACES) && done_crc==expected_crc));
            assert(!fence || !s_ready);
            cover(!$stable(active));
            cover(done_valid && done_status==BAD_CRC);
            cover(done_valid && done_status==STALE && done_words!=0);
        end
    end
`endif
endmodule

`default_nettype wire
