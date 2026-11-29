`timescale 1ns/1ps
`default_nettype none
`include "reserve_codes.svh"

// Optional controller between a scheduled auction result stream and a
// continuous reserve matcher. Both native interfaces retain their own ABI.
module auction_reserve_cutover #(
    parameter integer BANKS = 3,
    parameter integer AUCTION_PRICES = 16,
    parameter integer AUCTION_SLOTS = 16,
    parameter integer RESERVE_PRICES = 12,
    parameter integer RESERVE_SLOTS = 12,
    parameter integer QTY_W = 16,
    parameter integer OWNER_W = 8,
    parameter integer EPOCH_W = 16,
    parameter integer TAG_W = 16,
    parameter integer SEQ_W = 16,
    parameter integer MAX_HOST_OUTSTANDING = 32,
    localparam integer BANK_W = $clog2(BANKS+1),
    localparam integer AP_W = $clog2(AUCTION_PRICES+1),
    localparam integer AI_W = $clog2(AUCTION_SLOTS+1),
    localparam integer AS_W = QTY_W+AI_W,
    localparam integer RP_W = $clog2(RESERVE_PRICES+1),
    localparam integer RI_W = $clog2(RESERVE_SLOTS+1),
    localparam integer RS_W = QTY_W+RI_W,
    localparam integer AU_W = 13+EPOCH_W+TAG_W+5*AI_W+2*OWNER_W+AP_W+3*AS_W,
    localparam integer CMD_W = 8+RI_W+RP_W+3*QTY_W+OWNER_W,
    localparam integer RES_W = 11+RI_W+RP_W+5*QTY_W+OWNER_W+2*RS_W+RI_W,
    localparam integer ROW_W = 1+RI_W+RP_W+QTY_W+OWNER_W,
    localparam integer RECEIPT_W = BANK_W+TAG_W+2*SEQ_W+RI_W+RES_W
) (
    input wire clk, rst,
    input wire start_valid,
    output wire start_ready,
    input wire [BANK_W-1:0] start_bank,
    input wire [EPOCH_W-1:0] start_epoch,
    input wire [TAG_W-1:0] start_tag,
    input wire [31:0] start_wait_cycles,
    output wire [BANKS-1:0] frozen_banks,
    output logic [BANKS-1:0] quarantined_banks,

    // Observe the rising-edge transfer of the ordinary auction event.
    input wire auction_transfer,
    input wire [BANK_W-1:0] auction_bank,
    input wire [SEQ_W-1:0] auction_command, auction_sequence,
    input wire auction_scheduled,
    input wire [1:0] auction_wrapper,
    input wire [AU_W-1:0] auction_result,

    input wire host_valid,
    output wire host_ready,
    input wire [BANK_W-1:0] host_bank,
    input wire [TAG_W-1:0] host_tag,
    input wire [CMD_W-1:0] host_command,
    output wire host_result_valid,
    input wire host_result_ready,
    output wire [RECEIPT_W-1:0] host_result,

    output wire native_valid,
    input wire native_ready,
    output logic [BANK_W-1:0] native_bank,
    output logic [TAG_W-1:0] native_tag,
    output logic [CMD_W-1:0] native_command,
    input wire native_result_valid,
    output wire native_result_ready,
    input wire [BANK_W-1:0] native_result_bank,
    input wire [TAG_W-1:0] native_result_tag,
    input wire [SEQ_W-1:0] native_result_command, native_result_sequence,
    input wire [RI_W-1:0] native_result_order,
    input wire [RES_W-1:0] native_result,

    output wire done_valid,
    input wire done_ready,
    output logic [3:0] done_status,
    output logic [BANK_W-1:0] done_bank,
    output logic [EPOCH_W-1:0] done_epoch,
    output logic [TAG_W-1:0] done_tag,
    output wire [SEQ_W-1:0] done_auction_command, done_auction_sequence,
    output logic [SEQ_W-1:0] done_reserve_sequence,
    output wire [AP_W-1:0] done_clearing_price,
    output wire [AS_W-1:0] done_paired_quantity,
    output wire [AI_W-1:0] done_trades, done_expires,
    output wire [RI_W-1:0] done_carries,
    output logic [RI_W-1:0] done_previous_orders,
    output logic [3:0] done_native_reason,
    output logic done_committed,
    input wire [RI_W-1:0] audit_index,
    output wire audit_valid,
    output wire [ROW_W-1:0] audit_data,
    output logic [2:0] phase
);
    localparam integer BANK_ADDR_W = BANKS > 1 ? $clog2(BANKS) : 1;
    localparam integer HOST_COUNT_W = $clog2(MAX_HOST_OUTSTANDING+1);
    localparam logic [2:0] IDLE=0, CAPTURE=1, DRAIN=2, ISSUE=3, REPLY=4, REPORT=5;
    localparam logic [2:0] PROBE=0, STAGE=1, LOAD_ROW=2, COMMIT=3, ABORT=4;
    localparam logic [3:0] OK=0, BAD_BANK=1, CLOSE_TIMEOUT=2, CLOSE_TRACE=3, CARRY_LIMIT=4,
                           BOOK_NOT_EMPTY=5, BOOK_REJECTED=6, BOOK_PROTOCOL=7, BOOK_UNCERTAIN=8,
                           BANK_QUARANTINED=9;
    typedef struct packed {
        logic [3:0] kind;
        logic last, side;
        logic [RI_W-1:0] maker;
        logic [RP_W-1:0] price;
        logic [QTY_W-1:0] quantity, remaining, total, visible, peak;
        logic [OWNER_W-1:0] owner;
        logic refill;
        logic [RS_W-1:0] level_total, level_visible;
        logic [RI_W-1:0] count;
        logic [3:0] reason;
    } reserve_result_t;
    reserve_result_t reply;
    assign reply = native_result;

    logic selected_valid;
    logic [2:0] operation;
    logic pending, favor_host;
    logic [HOST_COUNT_W-1:0] outstanding [0:BANKS-1];
    logic [SEQ_W-1:0] next_native_command [0:BANKS-1];
    logic [SEQ_W-1:0] expected_reply_sequence;
    logic [RI_W-1:0] row_index, probe_count;
    logic invalid_probe;
    logic [3:0] abort_status;
    wire capture_done;
    wire [1:0] capture_status;
    wire [SEQ_W-1:0] capture_command, capture_sequence;
    wire [AP_W-1:0] clearing_price;
    wire [AS_W-1:0] paired_quantity;
    wire [AI_W-1:0] trade_count, expire_count;
    wire [RI_W-1:0] carry_count;
    wire [ROW_W-1:0] row_data, captured_audit;
    wire row_valid, captured_audit_valid;
    wire row_side;
    wire [RI_W-1:0] row_id;
    wire [RP_W-1:0] row_price;
    wire [QTY_W-1:0] row_quantity;
    wire [OWNER_W-1:0] row_owner;
    assign {row_side,row_id,row_price,row_quantity,row_owner} = row_data;

    wire start_known = int'(start_bank) < BANKS;
    wire [BANK_ADDR_W-1:0] start_index = start_known ? BANK_ADDR_W'(start_bank) : '0;
    wire start_fire = start_valid && start_ready;
    wire arm = start_fire && start_known && !quarantined_banks[start_index];
    wire [BANK_ADDR_W-1:0] selected_index = selected_valid ? BANK_ADDR_W'(done_bank) : '0;
    wire host_known = int'(host_bank) < BANKS;
    wire [BANK_ADDR_W-1:0] host_index = host_known ? BANK_ADDR_W'(host_bank) : '0;
    wire host_allowed = !host_known || (!frozen_banks[host_index] &&
                        !(arm && host_bank == start_bank) &&
                        outstanding[host_index] < HOST_COUNT_W'(MAX_HOST_OUTSTANDING));
    wire space = !pending || native_ready;
    wire wants_command = phase == ISSUE;
    wire take_host = host_valid && host_ready;
    wire take_internal = !rst && space && wants_command && !take_host;
    wire internal_result = phase == REPLY && native_result_bank == done_bank;
    wire ordinary_end = host_result_valid && host_result_ready && reply.last;
    wire internal_fire = !rst && native_result_valid && internal_result;
    wire response_identity = native_result_tag == done_tag &&
                             native_result_command == expected_reply_sequence;
    wire rejected = reply.kind == `RM_EV_REJECT && reply.last && reply.reason != 0;
    wire native_shape_ok = reply.quantity == 0 && reply.remaining == 0 && !reply.refill &&
                           reply.level_total == 0 && reply.level_visible == 0;
    wire import_ok = reply.kind == `RM_EV_IMPORT && reply.last && reply.reason == 0 && native_shape_ok;
    wire snapshot_good = response_identity && native_result_order == 0 && native_shape_ok &&
                         reply.kind == `RM_EV_SNAPSHOT && reply.reason == 0 && reply.count == probe_count;
    wire row_echo = row_valid && native_result_order == row_id && reply.maker == row_id &&
                    reply.count == row_index + 1'b1 && reply.side == row_side &&
                    reply.price == row_price && reply.total == row_quantity &&
                    reply.visible == row_quantity && reply.peak == 0 && reply.owner == row_owner;

    logic [CMD_W-1:0] internal_command;
    always_comb begin
        internal_command = { `RM_SNAPSHOT, (CMD_W-3)'(0) };
        case (operation)
            STAGE: internal_command = {
                `RM_IMPORT,`RM_IMPORT_BEGIN,3'd0,carry_count,(RP_W+3*QTY_W+OWNER_W)'(0)
            };
            LOAD_ROW: internal_command = {
                `RM_IMPORT,`RM_IMPORT_ROW,2'd0,row_side,row_id,row_price,
                row_quantity,QTY_W'(0),row_quantity,row_owner
            };
            COMMIT: internal_command = { `RM_IMPORT,`RM_IMPORT_COMMIT,(CMD_W-5)'(0) };
            ABORT: internal_command = { `RM_IMPORT,`RM_IMPORT_ABORT,(CMD_W-5)'(0) };
            default: ;
        endcase
    end

    assign start_ready = !rst && phase == IDLE;
    assign done_valid = !rst && phase == REPORT;
    assign host_ready = !rst && space && host_allowed && (!wants_command || favor_host);
    assign native_valid = !rst && pending;
    assign native_result_ready = !rst && (internal_result || host_result_ready);
    assign host_result_valid = !rst && native_result_valid && !internal_result;
    assign host_result = {native_result_bank,native_result_tag,native_result_command,
                          native_result_sequence,native_result_order,native_result};
    assign done_auction_command = selected_valid ? capture_command : '0;
    assign done_auction_sequence = selected_valid ? capture_sequence : '0;
    assign done_clearing_price = selected_valid ? clearing_price : '0;
    assign done_paired_quantity = selected_valid ? paired_quantity : '0;
    assign done_trades = selected_valid ? trade_count : '0;
    assign done_expires = selected_valid ? expire_count : '0;
    assign done_carries = selected_valid ? carry_count : '0;
    assign audit_valid = selected_valid && captured_audit_valid;
    assign audit_data = audit_valid ? captured_audit : '0;

    auction_close_capture #(
        .BANKS(BANKS),.AUCTION_PRICES(AUCTION_PRICES),.AUCTION_SLOTS(AUCTION_SLOTS),
        .RESERVE_PRICES(RESERVE_PRICES),.RESERVE_SLOTS(RESERVE_SLOTS),.QTY_W(QTY_W),
        .OWNER_W(OWNER_W),.EPOCH_W(EPOCH_W),.TAG_W(TAG_W),.SEQ_W(SEQ_W)
    ) capture_close (
        .clk,.rst,.arm,.bank(start_bank),.epoch(start_epoch),.tag(start_tag),.wait_cycles(start_wait_cycles),
        .transfer(auction_transfer),.event_bank(auction_bank),.event_command(auction_command),
        .event_sequence(auction_sequence),.event_scheduled(auction_scheduled),.event_wrapper(auction_wrapper),
        .event_data(auction_result),.done(capture_done),.status(capture_status),
        .close_command(capture_command),.last_sequence(capture_sequence),.clearing_price,
        .paired_quantity,.trade_count,.expire_count,.carry_count,.row_index,.row_data,.row_valid,
        .audit_index,.audit_data(captured_audit),.audit_valid(captured_audit_valid)
    );

    for (genvar n=0; n<BANKS; n++) begin : lanes
        localparam logic [BANK_W-1:0] BANK = BANK_W'(n);
        assign frozen_banks[n] = quarantined_banks[n] ||
                                (phase != IDLE && selected_valid && done_bank == BANK);
        wire host_entering = take_host && host_bank == BANK;
        wire leaving = ordinary_end && native_result_bank == BANK && outstanding[n] != 0;
        always_ff @(posedge clk) begin
            if (rst) begin
                outstanding[n] <= 0;
                next_native_command[n] <= 0;
            end else begin
                case ({host_entering,leaving})
                    2'b10: outstanding[n] <= outstanding[n] + 1'b1;
                    2'b01: outstanding[n] <= outstanding[n] - 1'b1;
                    default: ;
                endcase
                if (native_valid && native_ready && native_bank == BANK)
                    next_native_command[n] <= next_native_command[n] + 1'b1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {pending,favor_host,native_bank,native_tag,native_command} <= '0;
        end else if (space) begin
            pending <= take_host || take_internal;
            if (take_host) begin
                favor_host <= 0;
                {native_bank,native_tag,native_command} <= {host_bank,host_tag,host_command};
            end else if (take_internal) begin
                favor_host <= 1;
                {native_bank,native_tag,native_command} <= {done_bank,done_tag,internal_command};
            end
        end
    end

    task automatic finish(input logic [3:0] status);
        begin
            done_status <= status;
            phase <= REPORT;
        end
    endtask

    task automatic issue(input logic [2:0] next_operation);
        begin
            operation <= next_operation;
            phase <= ISSUE;
        end
    endtask

    task automatic uncertain_book;
        begin
            quarantined_banks[selected_index] <= 1;
            finish(BOOK_UNCERTAIN);
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {selected_valid,operation,quarantined_banks,expected_reply_sequence} <= '0;
            {row_index,probe_count,invalid_probe,abort_status} <= '0;
            {done_status,done_bank,done_epoch,done_tag,done_reserve_sequence,
             done_previous_orders,done_native_reason,done_committed} <= '0;
        end else begin
            case (phase)
                IDLE: if (start_fire) begin
                    selected_valid <= arm;
                    {done_bank,done_epoch,done_tag} <= {start_bank,start_epoch,start_tag};
                    {done_reserve_sequence,done_previous_orders,done_native_reason,done_committed} <= '0;
                    {row_index,probe_count,invalid_probe,abort_status} <= '0;
                    if (arm)
                        phase <= CAPTURE;
                    else
                        finish(start_known ? BANK_QUARANTINED : BAD_BANK);
                end
                CAPTURE: if (capture_done) begin
                    case (capture_status)
                        0: phase <= DRAIN;
                        1: finish(CLOSE_TIMEOUT);
                        2: finish(CLOSE_TRACE);
                        default: finish(CARRY_LIMIT);
                    endcase
                end
                DRAIN: if (outstanding[selected_index] == 0)
                    issue(PROBE);
                ISSUE: if (take_internal) begin
                    expected_reply_sequence <= next_native_command[selected_index];
                    phase <= REPLY;
                end
                REPLY: if (internal_fire) begin
                    done_reserve_sequence <= native_result_sequence;
                    if (!response_identity || reply.last || operation == PROBE) begin
                        case (operation)
                            PROBE: begin
                                if (snapshot_good && !reply.last) begin
                                    if (probe_count == RI_W'(RESERVE_SLOTS))
                                        invalid_probe <= 1;
                                    else
                                        probe_count <= probe_count + 1'b1;
                                end else if (!reply.last) begin
                                    invalid_probe <= 1;
                                end else if (invalid_probe || !snapshot_good) begin
                                    done_native_reason <= reply.reason;
                                    finish(response_identity && rejected ? BOOK_REJECTED : BOOK_PROTOCOL);
                                end else begin
                                    done_previous_orders <= reply.count;
                                    if (reply.count == 0)
                                        issue(STAGE);
                                    else
                                        finish(BOOK_NOT_EMPTY);
                                end
                            end
                            STAGE: begin
                                if (response_identity && import_ok && reply.count == 0 && native_result_order == carry_count) begin
                                    if (carry_count == 0) issue(COMMIT);
                                    else issue(LOAD_ROW);
                                end else if (response_identity && rejected && native_result_order == carry_count) begin
                                    done_native_reason <= reply.reason;
                                    finish(BOOK_REJECTED);
                                end else
                                    uncertain_book();
                            end
                            LOAD_ROW: begin
                                if (response_identity && import_ok && row_echo) begin
                                    if (row_index + 1'b1 == carry_count)
                                        issue(COMMIT);
                                    else begin
                                        row_index <= row_index + 1'b1;
                                        issue(LOAD_ROW);
                                    end
                                end else begin
                                    done_native_reason <= reply.reason;
                                    abort_status <= response_identity && rejected ? BOOK_REJECTED : BOOK_PROTOCOL;
                                    issue(ABORT);
                                end
                            end
                            COMMIT: begin
                                if (response_identity && import_ok && reply.count == carry_count && native_result_order == 0) begin
                                    done_committed <= 1;
                                    finish(OK);
                                end else if (response_identity && rejected && native_result_order == 0) begin
                                    done_native_reason <= reply.reason;
                                    abort_status <= BOOK_REJECTED;
                                    issue(ABORT);
                                end else
                                    uncertain_book();
                            end
                            ABORT: begin
                                if (response_identity && import_ok && native_result_order == 0)
                                    finish(abort_status);
                                else
                                    uncertain_book();
                            end
                            default: uncertain_book();
                        endcase
                    end else begin
                        // A nonterminal event for a native IMPORT command cannot
                        // establish which mutations the native book performed.
                        uncertain_book();
                    end
                end
                REPORT: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_CUTOVER
    logic formal_past = 0;
    logic verified_close, empty_book, import_owned;
    logic [RI_W-1:0] admitted_rows;

    always_ff @(posedge clk) begin
        formal_past <= 1;
        if (!formal_past)
            assume(rst);
        if (rst || start_fire) begin
            {verified_close,empty_book,import_owned,admitted_rows} <= 0;
        end else begin
            if (phase == CAPTURE && capture_done && capture_status == 0)
                verified_close <= 1;
            if (internal_fire && operation == PROBE && snapshot_good && reply.last &&
                !invalid_probe && reply.count == 0)
                empty_book <= 1;
            if (internal_fire && operation == STAGE && response_identity && import_ok &&
                reply.count == 0 && native_result_order == carry_count)
                import_owned <= 1;
            if (internal_fire && operation == LOAD_ROW && response_identity && import_ok && row_echo)
                admitted_rows <= admitted_rows + 1'b1;
        end

        if (formal_past && !rst && !$past(rst)) begin
            if ($past(native_valid && !native_ready)) begin
                assert(native_valid);
                assert($stable({native_bank,native_tag,native_command}));
            end
            if ($past(done_valid && !done_ready)) begin
                assert(done_valid);
                assert($stable({
                    done_status,done_bank,done_epoch,done_tag,done_auction_command,done_auction_sequence,
                    done_reserve_sequence,done_clearing_price,done_paired_quantity,done_trades,done_expires,
                    done_carries,done_previous_orders,done_native_reason,done_committed
                }));
            end
            if (take_host && host_known)
                assert(!frozen_banks[host_index]);
            if (internal_fire)
                assert(!host_result_valid && native_result_ready && frozen_banks[selected_index]);
            if (take_internal) begin
                assert(verified_close && frozen_banks[selected_index]);
                assert(outstanding[selected_index] == 0);
                if (operation != PROBE)
                    assert(empty_book);
                if (operation == LOAD_ROW || operation == COMMIT || operation == ABORT)
                    assert(import_owned);
                if (operation == COMMIT)
                    assert(admitted_rows == carry_count);
            end
            if (done_valid) begin
                assert(done_committed == (done_status == OK));
                if (done_status == BOOK_UNCERTAIN)
                    assert(quarantined_banks[selected_index]);
                if (!$past(done_valid) && done_committed)
                    assert($past(internal_fire && operation == COMMIT && response_identity && import_ok));
            end
            assert((quarantined_banks & $past(quarantined_banks)) == $past(quarantined_banks));
            cover(done_valid && done_committed && done_carries != 0);
            cover(done_valid && done_status == BOOK_NOT_EMPTY);
            cover(done_valid && done_status == BOOK_UNCERTAIN);
            cover(done_valid && done_status == CARRY_LIMIT);
        end
    end
`endif
endmodule

`default_nettype wire
