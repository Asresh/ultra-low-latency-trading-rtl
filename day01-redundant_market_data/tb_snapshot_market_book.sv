`timescale 1ns/1ps
`default_nettype none

module tb_snapshot_market_book #(
    parameter integer ORDERS = 5,
    localparam integer SLOTS = 3, EPOCH_W = 4, WAIT_W = 4, DELTAS = 5,
    localparam integer KEY_W = 2, SLOT_W = 2, COUNT_W = $clog2(2*ORDERS+2),
    localparam integer SIZE_W = $clog2(ORDERS+1), TOTAL_W = 32+$clog2(ORDERS),
    localparam integer OCC_W = 3
);
    logic clk = 0, rst = 1;
    always #5 clk = !clk;

    logic publish_enable;
    logic begin_valid;
    wire begin_ready;
    logic [31:0] begin_id;
    logic [KEY_W-1:0] begin_slot;
    logic [EPOCH_W-1:0] begin_expected_epoch;
    logic [79:0] begin_session;
    logic [63:0] begin_sequence;
    logic [COUNT_W-1:0] begin_rows;
    logic [31:0] begin_crc;
    logic begin_force;
    logic [WAIT_W-1:0] begin_spacing;
    logic row_valid;
    wire row_ready;
    logic [31:0] row_id;
    logic [127:0] row_word;
    logic row_last;
    wire done_valid;
    logic done_ready;
    wire [31:0] done_id;
    wire [KEY_W-1:0] done_slot;
    wire [3:0] done_status;
    wire [EPOCH_W-1:0] done_native_epoch;
    wire done_native_installed, done_book_committed;
    wire [OCC_W-1:0] done_buffered;
    wire [31:0] done_actual_crc;
    logic [1:0] feed_valid;
    wire [1:0] feed_ready;
    logic [127:0] feed_data;
    logic [15:0] feed_keep;
    logic [1:0] feed_first, feed_last;
    logic [2*KEY_W-1:0] feed_slots;
    wire request_valid;
    logic request_ready;
    wire [SLOT_W-1:0] request_slot;
    wire [EPOCH_W-1:0] request_epoch;
    wire [159:0] request_data;
    wire [SLOTS-1:0] route_fenced, route_quarantined, book_available, book_faulted;
    wire [3:0] cutover_phase;
    wire scope_gap;
    wire [OCC_W-1:0] delta_used;
    wire stage_active;
    wire [2:0] stage_error;
    wire [31:0] unexpected_restore;
    wire receipt_valid;
    logic receipt_ready;
    wire [3:0] receipt_status;
    wire [KEY_W-1:0] receipt_slot;
    wire [EPOCH_W-1:0] receipt_epoch;
    wire [63:0] receipt_sequence, receipt_reference;
    wire [7:0] receipt_type;
    wire [31:0] receipt_remaining;
    logic lookup_valid;
    wire lookup_ready;
    logic [31:0] lookup_tag;
    logic [KEY_W-1:0] lookup_slot;
    logic lookup_level;
    logic [63:0] lookup_reference;
    logic [15:0] lookup_locate;
    logic [7:0] lookup_side;
    wire query_valid;
    logic query_ready;
    wire [31:0] query_tag;
    wire [KEY_W-1:0] query_slot;
    wire query_level;
    wire [2:0] query_status;
    wire [EPOCH_W-1:0] query_epoch;
    wire [63:0] query_sequence;
    wire [SIZE_W-1:0] query_book_size, query_order_count;
    wire [63:0] query_reference;
    wire [15:0] query_locate;
    wire [7:0] query_side;
    wire [31:0] query_price;
    wire [TOTAL_W-1:0] query_shares;
    wire [3:0] query_fault;
    wire [63:0] query_fault_sequence;


`ifdef REFERENCE_NATIVE
    wire [SLOTS-1:0] reference_faulted;
    logic ref_lookup_valid, ref_query_ready;
    wire ref_lookup_ready, ref_query_valid;
    logic [31:0] ref_lookup_tag;
    logic [KEY_W-1:0] ref_lookup_slot;
    logic [EPOCH_W-1:0] ref_lookup_epoch;
    logic [15:0] ref_lookup_locate;
    logic [7:0] ref_lookup_market;
    wire [31:0] ref_query_tag;
    wire [KEY_W-1:0] ref_query_slot;
    wire [15:0] ref_query_locate;
    wire [7:0] ref_query_market;
    wire [2:0] ref_query_status, ref_query_present, ref_query_fault;
    wire [EPOCH_W-1:0] ref_query_epoch;
    wire [63:0] ref_query_next_sequence, ref_query_symbol;
    wire ref_query_regular_eligible, ref_query_day_start;
    wire [159:0] ref_query_directory;
    wire [47:0] ref_query_action;
    wire [7:0] ref_query_sho, ref_query_system, ref_query_breach;
    wire [2:0] ref_query_halt_known, ref_query_halt_observed, ref_query_halted;
    wire [63:0] ref_query_system_sequence, ref_query_breach_sequence;
    wire [63:0] ref_query_directory_sequence, ref_query_action_sequence, ref_query_sho_sequence;
    wire [191:0] ref_query_halt_sequences;
    wire [63:0] ref_query_fault_sequence;
    integer ref_seen = 0;
    logic holding_ref = 0;
    localparam integer REF_BUS_W = 32+KEY_W+16+8+3+EPOCH_W+64+2+64+3+160+48+8+9+16+192+6*64+3;
    wire [REF_BUS_W-1:0] ref_bus = {
        ref_query_tag, ref_query_slot, ref_query_locate, ref_query_market,
        ref_query_status, ref_query_epoch, ref_query_next_sequence,
        ref_query_regular_eligible, ref_query_day_start, ref_query_symbol,
        ref_query_present, ref_query_directory, ref_query_action, ref_query_sho,
        ref_query_halt_known, ref_query_halt_observed, ref_query_halted, ref_query_system, ref_query_breach,
        ref_query_system_sequence, ref_query_breach_sequence,
        ref_query_directory_sequence, ref_query_action_sequence, ref_query_sho_sequence,
        ref_query_halt_sequences, ref_query_fault, ref_query_fault_sequence
    };
    logic [REF_BUS_W-1:0] saved_ref;
`endif

`ifndef REFERENCE_NATIVE
    `define BOOK_IMPL dut.implementation
    snapshot_market_book #(
`else
    `define BOOK_IMPL dut
    reference_snapshot_market_book #(
        .REFERENCE_ENTRIES(4),
        .REFERENCE_FILTER_SLOTS(3'b010),
        .REFERENCE_LOCATES({64'b0, 16'b0, 16'b0, 16'd16, 16'd15, 64'b0}),
`endif
        .SLOTS(SLOTS), .PACKET_BYTES(256), .MESSAGE_BYTES(64), .BLOCKS(8),
        .WINDOW(8), .GAP_TICKS(32), .REQUEST_MAX(8),
        .EPOCH_W(EPOCH_W), .WAIT_W(WAIT_W), .ORDERS(ORDERS), .DELTAS(DELTAS)
    ) dut (.*);

    integer audit = 0, cycle = 0, partition = 0;

`ifdef REFERENCE_NATIVE
    always @(posedge clk) begin
        if (rst) begin
            if (ref_query_valid || reference_faulted != 0)
                $fatal(1, "reference status survived reset");
            holding_ref <= 0;
        end else begin
            if (holding_ref && (!ref_query_valid || ref_bus !== saved_ref))
                $fatal(1, "stalled reference lookup changed across a feed transfer");
            holding_ref <= ref_query_valid && !ref_query_ready;
            saved_ref <= ref_bus;
            if (ref_query_valid && ref_query_ready) begin
                ref_seen <= ref_seen + 1;
                $fdisplay(audit,"V %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                          partition, ref_query_tag, ref_query_slot, ref_query_locate, ref_query_market,
                          ref_query_status, ref_query_epoch, ref_query_next_sequence,
                          ref_query_regular_eligible, ref_query_day_start, ref_query_symbol,
                          ref_query_present, ref_query_directory, ref_query_action, ref_query_sho,
                          ref_query_halt_known, ref_query_halt_observed, ref_query_halted,
                          ref_query_system, ref_query_breach, ref_query_system_sequence,
                          ref_query_breach_sequence, ref_query_directory_sequence, ref_query_action_sequence,
                          ref_query_sho_sequence, ref_query_halt_sequences, ref_query_fault,
                          ref_query_fault_sequence);
            end
        end
    end
`endif
    integer done_seen = 0, live_seen = 0, query_seen = 0;
    integer buffered_seen = 0, request_seen = 0;
    logic hold_query = 0, hold_receipt = 0, hold_done = 0;
    localparam integer QUERY_W = 32+KEY_W+1+3+EPOCH_W+64+2*SIZE_W+64+16+8+32+TOTAL_W+4+64;
    localparam integer RCPT_W = 4+KEY_W+EPOCH_W+128+8+32;
    localparam integer DONE_W = 32+KEY_W+4+EPOCH_W+2+OCC_W+32;
    wire [QUERY_W-1:0] query_bus = {
        query_tag,query_slot,query_level,query_status,query_epoch,query_sequence,
        query_book_size,query_order_count,query_reference,query_locate,query_side,
        query_price,query_shares,query_fault,query_fault_sequence
    };
    wire [RCPT_W-1:0] receipt_bus = {
        receipt_status,receipt_slot,receipt_epoch,receipt_sequence,receipt_reference,
        receipt_type,receipt_remaining
    };
    wire [DONE_W-1:0] done_bus = {
        done_id,done_slot,done_status,done_native_epoch,done_native_installed,
        done_book_committed,done_buffered,done_actual_crc
    };
    logic [QUERY_W-1:0] saved_query;
    logic [RCPT_W-1:0] saved_receipt;
    logic [DONE_W-1:0] saved_done;

    always @(posedge clk) begin
        cycle <= cycle + 1;
        if (cycle > 100000)
            $fatal(1,"fixture timed out at cycle %0d, phase %0d, queries %0d, receipts %0d",
                   cycle,cutover_phase,query_seen,live_seen);
        if (rst) begin
            hold_query <= 0;
            hold_receipt <= 0;
            hold_done <= 0;
            if ({book_available,book_faulted,query_valid,receipt_valid,done_valid} !== '0)
                $fatal(1,"book interface leaked old state during reset");
        end else begin
            if (hold_query && (!query_valid || query_bus !== saved_query))
                $fatal(1,"held query changed at cycle %0d",cycle);
            if (hold_receipt && (!receipt_valid || receipt_bus !== saved_receipt))
                $fatal(1,"held receipt changed at cycle %0d",cycle);
            if (hold_done && (!done_valid || done_bus !== saved_done))
                $fatal(1,"held cutover completion changed at cycle %0d",cycle);
            hold_query <= query_valid && !query_ready;
            hold_receipt <= receipt_valid && !receipt_ready;
            hold_done <= done_valid && !done_ready;
            saved_query <= query_bus;
            saved_receipt <= receipt_bus;
            saved_done <= done_bus;

            if (`BOOK_IMPL.event_valid && `BOOK_IMPL.event_ready)
                $fdisplay(audit,"N %h %h %h %h",partition,`BOOK_IMPL.event_slot,`BOOK_IMPL.event_epoch,`BOOK_IMPL.event_data);
            if (receipt_valid && receipt_ready) begin
                live_seen <= live_seen + 1;
                $fdisplay(audit,"R %h %h %h %h %h %h %h %h",partition,receipt_slot,receipt_epoch,
                          receipt_sequence,receipt_type,receipt_reference,receipt_status,receipt_remaining);
            end
            if (query_valid && query_ready) begin
                query_seen <= query_seen + 1;
                $fdisplay(audit,"Q %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                          partition,query_tag,query_slot,query_level,query_status,query_epoch,
                          query_sequence,query_book_size,query_order_count,query_reference,
                          query_locate,query_side,query_price,query_shares,query_fault,query_fault_sequence);
            end
            if (done_valid && done_ready) begin
                done_seen <= done_seen + 1;
                $fdisplay(audit,"D %h %h %h %h %h %h %h %h %h",partition,done_id,done_slot,done_status,
                          done_native_epoch,done_native_installed,done_book_committed,done_buffered,done_actual_crc);
            end
            if (`BOOK_IMPL.restore_valid && `BOOK_IMPL.restore_ready && `BOOK_IMPL.restore_kind == 2)
                $fdisplay(audit,"C %h %h %h %h %h",partition,`BOOK_IMPL.restore_id,`BOOK_IMPL.restore_slot,
                          `BOOK_IMPL.restore_epoch,`BOOK_IMPL.restore_sequence);
            if (delta_used != 0)
                buffered_seen <= buffered_seen + 1;
            if (request_valid && request_ready) begin
                request_seen <= request_seen + 1;
                $fdisplay(audit,"T %h %h %h %h",partition,request_slot,request_epoch,request_data);
            end
        end
    end

    integer source, fields;
    integer lane, slot, option, number, type_id, count, expected;
    logic [587:0] injected_event;
    logic [SLOT_W-1:0] injected_slot;
    logic [EPOCH_W-1:0] injected_epoch;
    logic [63:0] beat;
    logic [7:0] keep;
    logic [1:0] frame;
    string directory, waves, action;

    task automatic clock_step;
        @(posedge clk);
        @(negedge clk);
    endtask

    initial begin
        if (!$value$plusargs("out=%s",directory))
            $fatal(1,"configure +out=DIR");
        source = $fopen({directory,"/stimulus.txt"},"r");
        audit = $fopen({directory,"/observed.txt"},"w");
        if (!source || !audit)
            $fatal(1,"cannot open stimulus or audit");
        if ($value$plusargs("waves=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(1,tb_snapshot_market_book);
            $dumpvars(1,tb_snapshot_market_book.`BOOK_IMPL);
            $dumpvars(1,tb_snapshot_market_book.`BOOK_IMPL.displayed_book);
        end
`ifdef REFERENCE_NATIVE
        ref_lookup_valid = 0;
        ref_query_ready = 1;
`endif
        begin_valid = 0;
        row_valid = 0;
        lookup_valid = 0;
        publish_enable = 1;
        done_ready = 1;
        receipt_ready = 1;
        query_ready = 1;
        request_ready = 1;
        feed_valid = 0;
        feed_first = 0;
        feed_last = 0;
        feed_slots = 0;
        feed_data = 0;
        feed_keep = 0;
        repeat (3) clock_step();
        rst = 0;

        while ($fscanf(source,"%s",action) == 1) begin
            case (action)
                "B": begin
                    fields = $fscanf(source,"%h %h %h %h %h %h %h %h %h",begin_id,begin_slot,
                                     begin_expected_epoch,begin_session,begin_sequence,begin_rows,
                                     begin_crc,begin_force,begin_spacing);
                    if (fields != 9)
                        $fatal(1,"short begin record");
                    begin_valid = 1;
                    do @(posedge clk); while (!begin_ready);
                    @(negedge clk);
                    begin_valid = 0;
                end
                "W": begin
                    fields = $fscanf(source,"%h %h %h",row_id,row_word,row_last);
                    if (fields != 3)
                        $fatal(1,"short restore record");
                    row_valid = 1;
                    do @(posedge clk); while (!row_ready);
                    @(negedge clk);
                    row_valid = 0;
                end
                "F": begin
                    fields = $fscanf(source,"%h %h %h %h %h",lane,slot,beat,keep,frame);
                    if (fields != 5 || lane < 0 || lane > 1 || slot < 0 || slot >= SLOTS)
                        $fatal(1,"bad feed record");
                    feed_valid[lane] = 1;
                    feed_slots[KEY_W*lane+:KEY_W] = KEY_W'(slot);
                    feed_data[64*lane+:64] = beat;
                    feed_keep[8*lane+:8] = keep;
                    feed_first[lane] = frame[1];
                    feed_last[lane] = frame[0];
                    do @(posedge clk); while (!feed_ready[lane]);
                    @(negedge clk);
                    feed_valid[lane] = 0;
                end
                "L": begin
                    fields = $fscanf(source,"%h %h %h %h %h %h",lookup_tag,lookup_slot,
                                     lookup_level,lookup_reference,lookup_locate,lookup_side);
                    if (fields != 6)
                        $fatal(1,"short book query");
                    lookup_valid = 1;
                    do @(posedge clk); while (!lookup_ready);
                    @(negedge clk);
                    lookup_valid = 0;
                end
`ifdef REFERENCE_NATIVE
                "V": begin
                    fields = $fscanf(source,"%h %h %h %h %h",ref_lookup_tag,ref_lookup_slot,
                                     ref_lookup_epoch,ref_lookup_locate,ref_lookup_market);
                    if (fields != 5)
                        $fatal(1,"short reference lookup");
                    ref_lookup_valid = 1;
                    do @(posedge clk); while (!ref_lookup_ready);
                    @(negedge clk);
                    ref_lookup_valid = 0;
                end
`endif
                "G": begin
                    fields = $fscanf(source,"%h %h",type_id,option);
                    if (fields != 2)
                        $fatal(1,"short gate");
                    case (type_id)
                        0: publish_enable = option != 0;
                        1: receipt_ready = option != 0;
                        2: query_ready = option != 0;
                        3: done_ready = option != 0;
`ifdef REFERENCE_NATIVE
                        4: ref_query_ready = option != 0;
`endif
                        default: $fatal(1,"unknown gate");
                    endcase
                end
                "C": begin
                    fields = $fscanf(source,"%h %h",type_id,expected);
                    if (fields != 2)
                        $fatal(1,"short barrier");
                    case (type_id)
                        0: repeat (expected) clock_step();
                        1: while (done_seen < expected) clock_step();
                        2: while (live_seen < expected) clock_step();
                        3: while (query_seen < expected) clock_step();
                        4: while (cutover_phase != 4'(expected)) clock_step();
                        5: while (delta_used < OCC_W'(expected)) clock_step();
                        6: while (request_seen < expected) clock_step();
                        7: while (!`BOOK_IMPL.s_valid || !`BOOK_IMPL.s_ready) clock_step();
`ifdef REFERENCE_NATIVE
                        8: while (ref_seen < expected) clock_step();
`endif
                        default: $fatal(1,"unknown barrier");
                    endcase
                end
                "M": begin
                    fields = $fscanf(source,"%h %h %h %h %h",option,number,type_id,count,expected);
                    if (fields != 5)
                        $fatal(1,"short monitor record");
                    if ({book_available,book_faulted,route_fenced,route_quarantined,stage_error} !==
                        {SLOTS'(option),SLOTS'(number),SLOTS'(type_id),SLOTS'(count),3'(expected)})
                        $fatal(1,"monitor differs at cycle %0d expected %h %h %h %h %h got %h %h %h %h %h",
                               cycle,option,number,type_id,count,expected,book_available,book_faulted,
                               route_fenced,route_quarantined,stage_error);
                end
                "J": begin
                    fields = $fscanf(source,"%h %h %h",injected_slot,injected_epoch,injected_event);
                    if (fields != 3 || `BOOK_IMPL.event_valid)
                        $fatal(1,"cannot inject into a live native stream");
                    force `BOOK_IMPL.event_valid = 1'b1;
                    force `BOOK_IMPL.event_slot = injected_slot;
                    force `BOOK_IMPL.event_epoch = injected_epoch;
                    force `BOOK_IMPL.event_data = injected_event;
                    @(posedge clk);
                    if (!`BOOK_IMPL.event_ready)
                        $fatal(1,"injected native fault did not transfer");
                    @(negedge clk);
                    release `BOOK_IMPL.event_valid;
                    release `BOOK_IMPL.event_slot;
                    release `BOOK_IMPL.event_epoch;
                    release `BOOK_IMPL.event_data;
                end
                "X": begin
                    partition = partition + 1;
                    rst = 1;
                    repeat (3) clock_step();
                    rst = 0;
                end
                default: $fatal(1,"unknown fixture action %s", action);
            endcase
        end
        repeat (6) clock_step();
        $fclose(source);
        $fclose(audit);
        $display("Native book ran %0d clocks with %0d ledgers, %0d readbacks and %0d completion words",
                 cycle,live_seen,query_seen,done_seen);
        $finish;
    end
`undef BOOK_IMPL
endmodule

`default_nettype wire
