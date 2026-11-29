`timescale 1ns/1ps
`default_nettype none

// One bounded displayed order table per slot. Snapshot writes target its inactive bank.
module mold_staged_book #(
    parameter integer SLOTS = 3,
    parameter integer EPOCH_W = 16,
    parameter integer ORDERS = 8,
    parameter integer MAX_ROWS = 2*ORDERS,
    parameter bit ENABLE_REFERENCE_DATA = 0,
    localparam integer KEY_W = $clog2(SLOTS+1),
    localparam integer COUNT_W = $clog2(MAX_ROWS+2),
    localparam integer SIZE_W = $clog2(ORDERS+1),
    localparam integer TOTAL_W = 32+$clog2(ORDERS)
) (
    input wire clk, rst,
    input wire publish_enable,
    input wire [SLOTS-1:0] route_fenced, route_quarantined,
    output wire [SLOTS-1:0] book_available, book_faulted,

    input wire restore_valid,
    output wire restore_ready,
    input wire [1:0] restore_kind,
    input wire [31:0] restore_id,
    input wire [KEY_W-1:0] restore_slot,
    input wire [EPOCH_W-1:0] restore_epoch,
    input wire [63:0] restore_sequence,
    input wire [COUNT_W-1:0] restore_count, restore_index,
    input wire [31:0] restore_crc,
    input wire [127:0] restore_word,
    output wire prepared_valid,
    input wire prepared_ready,
    output wire [31:0] prepared_id,
    output wire prepared_ok,
    output wire stage_active,
    output wire [2:0] stage_error,
    output wire [31:0] unexpected_restore,

    input wire s_valid,
    output wire s_ready,
    input wire [KEY_W-1:0] s_slot,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [587:0] s_data,
    output wire receipt_valid,
    input wire receipt_ready,
    output logic [3:0] receipt_status,
    output logic [KEY_W-1:0] receipt_slot,
    output logic [EPOCH_W-1:0] receipt_epoch,
    output logic [63:0] receipt_sequence, receipt_reference,
    output logic [7:0] receipt_type,
    output logic [31:0] receipt_remaining,

    input wire lookup_valid,
    output wire lookup_ready,
    input wire [31:0] lookup_tag,
    input wire [KEY_W-1:0] lookup_slot,
    input wire lookup_level,
    input wire [63:0] lookup_reference,
    input wire [15:0] lookup_locate,
    input wire [7:0] lookup_side,
    output wire query_valid,
    input wire query_ready,
    output logic [31:0] query_tag,
    output logic [KEY_W-1:0] query_slot,
    output logic query_level,
    output logic [2:0] query_status,
    output logic [EPOCH_W-1:0] query_epoch,
    output logic [63:0] query_sequence,
    output logic [SIZE_W-1:0] query_book_size, query_order_count,
    output logic [63:0] query_reference,
    output logic [15:0] query_locate,
    output logic [7:0] query_side,
    output logic [31:0] query_price,
    output logic [TOTAL_W-1:0] query_shares,
    output logic [3:0] query_fault,
    output logic [63:0] query_fault_sequence
);
    localparam integer SLOT_W = SLOTS > 1 ? $clog2(SLOTS) : 1;
    localparam integer ORDER_W = ORDERS > 1 ? $clog2(ORDERS) : 1;
    localparam logic [3:0] APPLIED = 0, NON_BOOK = 1, UNSEEDED = 2, BLOCKED = 3,
                           BAD_ROUTE = 4, BAD_SEQUENCE = 5, BAD_EVENT = 6,
                           MISSING = 7, DUPLICATE = 8, BAD_LOCATE = 9,
                           BAD_QUANTITY = 10, FULL = 11;
    localparam logic [2:0] FOUND = 0, NOT_FOUND = 1, NO_SNAPSHOT = 2,
                           ROUTE_FENCED = 3, QUARANTINED = 4, BAD_QUERY = 5;

    typedef struct packed {
        logic [63:0] order_ref;
        logic [15:0] locate;
        logic [7:0] side;
        logic [31:0] price;
        logic [31:0] shares;
    } order_t;

    logic [SLOTS-1:0] seeded, active_bank, faulted;
    logic [EPOCH_W-1:0] epochs [0:SLOTS-1];
    logic [63:0] sequences [0:SLOTS-1];
    logic [SIZE_W-1:0] sizes [0:SLOTS-1];
    logic [3:0] faults [0:SLOTS-1];
    logic [63:0] fault_sequences [0:SLOTS-1];
    logic [151:0] orders [0:SLOTS-1][0:1][0:ORDERS-1];
    logic [ORDERS-1:0] occupied [0:SLOTS-1][0:1];

    wire stage_clear, stage_write, stage_publish;
    wire [KEY_W-1:0] stage_slot;
    wire [EPOCH_W-1:0] stage_epoch;
    wire [63:0] stage_sequence;
    wire [SIZE_W-1:0] stage_size;
    wire [ORDER_W-1:0] stage_index;
    wire [151:0] stage_order;
    wire restore_key_ok = int'(restore_slot) < SLOTS;
    wire [SLOT_W-1:0] restore_key = restore_key_ok ? SLOT_W'(restore_slot) : '0;

    mold_book_restore #(
        .SLOTS(SLOTS), .EPOCH_W(EPOCH_W), .ORDERS(ORDERS), .MAX_ROWS(MAX_ROWS)
    ) image (
        .prior_seeded(restore_key_ok && seeded[restore_key]),
        .prior_epoch(epochs[restore_key]), .*
    );

    logic receipt_pending, query_pending;
    wire live_key_ok = int'(s_slot) < SLOTS;
    wire [SLOT_W-1:0] live_key = live_key_ok ? SLOT_W'(s_slot) : '0;
    wire active = active_bank[live_key];
    wire live_fire = s_valid && s_ready;
    wire live_same_publish = stage_publish && s_slot == stage_slot;
    wire [1:0] decode_result = s_data[587:586], sequence_disposition = s_data[585:584];
    wire [63:0] event_sequence = s_data[583:520], decoder_expected = s_data[519:456];
    wire [7:0] event_type = s_data[455:448], event_side = s_data[239:232];
    wire [63:0] event_ref = s_data[367:304], event_replacement = s_data[303:240];
    wire [15:0] event_locate = s_data[447:432];
    wire [31:0] event_shares = s_data[231:200], event_price = s_data[135:104];
    wire [231:0] unused_event_fields = {s_data[431:368], s_data[199:136], s_data[103:0]};

    logic found_ref, found_replacement, found_free;
    logic [ORDER_W-1:0] reference_index, free_index, live_index;
    logic [3:0] event_status;
    logic live_reclaim, live_create;
    order_t previous, updated, candidate;
    wire [63:0] result_ref = event_status == APPLIED && event_type == "U" ?
                             event_replacement :
                             event_status == NON_BOOK ? 64'd0 : event_ref;

    assign book_available = rst ? '0 : seeded & ~(faulted | route_fenced | route_quarantined);
    assign book_faulted = rst ? '0 : faulted;
    assign receipt_valid = !rst && receipt_pending;
    assign s_ready = !rst && !live_same_publish && (!receipt_pending || receipt_ready);

    function automatic logic passive_type(input logic [7:0] kind);
        case (kind)
            "S", "R", "H", "Y", "L", "V", "W", "K", "J", "h", "P", "Q", "B", "I", "N":
                passive_type = 1;
            default: passive_type = 0;
        endcase
    endfunction

    function automatic logic reference_type(input logic [7:0] kind);
        case (kind)
            "S", "R", "H", "Y", "h", "W": reference_type = 1;
            default: reference_type = 0;
        endcase
    endfunction

    always @* begin
        found_ref = 0;
        found_replacement = 0;
        found_free = 0;
        reference_index = 0;
        free_index = 0;
        previous = '0;
        for (integer pos = 0; pos < ORDERS; pos++) begin
            candidate = orders[live_key][active][pos];
            if (occupied[live_key][active][pos]) begin
                if (candidate.order_ref == event_ref) begin
                    found_ref = 1;
                    reference_index = ORDER_W'(pos);
                    previous = candidate;
                end
                if (candidate.order_ref == event_replacement)
                    found_replacement = 1;
            end else if (!found_free) begin
                found_free = 1;
                free_index = ORDER_W'(pos);
            end
        end
    end

    always @* begin
        event_status = APPLIED;
        live_index = reference_index;
        updated = previous;
        live_reclaim = 0;
        live_create = 0;

        if (!live_key_ok)
            event_status = BAD_ROUTE;
        else if (!seeded[live_key])
            event_status = UNSEEDED;
        else if (faulted[live_key] || route_quarantined[live_key])
            event_status = BLOCKED;
        else if (epochs[live_key] != s_epoch)
            event_status = BAD_ROUTE;
        else if (sequence_disposition != 0 || decoder_expected != event_sequence ||
                 sequences[live_key] != event_sequence)
            event_status = BAD_SEQUENCE;
        else if ((decode_result == 1 && passive_type(event_type)) ||
                 (ENABLE_REFERENCE_DATA && reference_type(event_type) && decode_result[1]))
            event_status = NON_BOOK;
        else if (decode_result != 0)
            event_status = BAD_EVENT;
        else if (event_type == "A" || event_type == "F") begin
            if (event_ref == 0 || (event_side != "B" && event_side != "S"))
                event_status = BAD_EVENT;
            else if (event_shares == 0 || event_price == 0)
                event_status = BAD_QUANTITY;
            else if (found_ref)
                event_status = DUPLICATE;
            else if (!found_free)
                event_status = FULL;
            else begin
                live_create = 1;
                live_index = free_index;
                updated = {event_ref,event_locate,event_side,event_price,event_shares};
            end
        end else if (event_type == "E" || event_type == "C" || event_type == "X" ||
                     event_type == "D" || event_type == "U") begin
            if (!found_ref)
                event_status = MISSING;
            else if (event_locate != previous.locate)
                event_status = BAD_LOCATE;
            else if (event_type == "D")
                live_reclaim = 1;
            else if (event_type == "U") begin
                if (event_replacement == 0)
                    event_status = BAD_EVENT;
                else if (found_replacement)
                    event_status = DUPLICATE;
                else if (event_shares == 0 || event_price == 0)
                    event_status = BAD_QUANTITY;
                else begin
                    updated.order_ref = event_replacement;
                    updated.shares = event_shares;
                    updated.price = event_price;
                end
            end else if (event_shares == 0 || event_shares > previous.shares)
                event_status = BAD_QUANTITY;
            else begin
                updated.shares = previous.shares - event_shares;
                live_reclaim = updated.shares == 0;
            end
        end else
            event_status = BAD_EVENT;
    end

    for (genvar slot = 0; slot < SLOTS; slot++) begin : g_slot
        localparam logic [KEY_W-1:0] SLOT = KEY_W'(slot);
        wire publish = stage_publish && stage_slot == SLOT;
        wire apply_event = live_fire && s_slot == SLOT;
        wire accepts_event = apply_event && (event_status == APPLIED || event_status == NON_BOOK);
        wire raises_fault = apply_event && seeded[slot] && !faulted[slot] && event_status >= BAD_ROUTE;

        always_ff @(posedge clk) begin
            if (rst) begin
                seeded[slot] <= 0;
                active_bank[slot] <= 0;
                faulted[slot] <= 0;
                epochs[slot] <= 0;
                sequences[slot] <= 0;
                sizes[slot] <= 0;
                faults[slot] <= 0;
                fault_sequences[slot] <= 0;
            end else if (publish) begin
                seeded[slot] <= 1;
                active_bank[slot] <= !active_bank[slot];
                faulted[slot] <= 0;
                epochs[slot] <= stage_epoch;
                sequences[slot] <= stage_sequence;
                sizes[slot] <= stage_size;
                faults[slot] <= 0;
                fault_sequences[slot] <= 0;
            end else begin
                if (accepts_event) begin
                    sequences[slot] <= sequences[slot] + 1'b1;
                    if (live_create)
                        sizes[slot] <= sizes[slot] + 1'b1;
                    else if (live_reclaim)
                        sizes[slot] <= sizes[slot] - 1'b1;
                end
                if (raises_fault) begin
                    faulted[slot] <= 1;
                    faults[slot] <= event_status;
                    fault_sequences[slot] <= event_sequence;
                end
            end
        end

        for (genvar bank = 0; bank < 2; bank++) begin : g_bank
            localparam logic BANK = bank != 0;
            wire inactive_target = active_bank[slot] != BANK && stage_slot == SLOT;
            wire clear = stage_clear && restore_slot == SLOT && active_bank[slot] != BANK;
            wire insert_image = stage_write && inactive_target;
            wire amend_live = apply_event && event_status == APPLIED && active_bank[slot] == BANK;

            always_ff @(posedge clk) begin
                if (rst || clear)
                    occupied[slot][bank] <= '0;
                else if (insert_image)
                    occupied[slot][bank][stage_index] <= 1;
                else if (amend_live)
                    occupied[slot][bank][live_index] <= !live_reclaim;
                if (insert_image)
                    orders[slot][bank][stage_index] <= stage_order;
                else if (amend_live && !live_reclaim)
                    orders[slot][bank][live_index] <= updated;
            end
        end

`ifdef FORMAL_BOOK
        logic initialized = 0;
        always @(posedge clk) begin
            initialized <= 1;
            if (!initialized)
                assume(rst);
            if (initialized && !$past(rst) && !rst) begin
                assert(int'(sizes[slot]) <= ORDERS);
                assert(int'(sizes[slot]) == $countones(occupied[slot][active_bank[slot]]));
                if ($past(publish)) begin
                    assert(active_bank[slot] != $past(active_bank[slot]));
                    assert(seeded[slot] && !faulted[slot]);
                    assert({epochs[slot],sequences[slot],sizes[slot]} ==
                           $past({stage_epoch,stage_sequence,stage_size}));
                end else begin
                    assert($stable({seeded[slot],active_bank[slot],epochs[slot]}));
                    if (!$past(accepts_event))
                        assert($stable({sequences[slot],sizes[slot]}));
                    else
                        assert(sequences[slot] == $past(sequences[slot]) + 64'd1);
                    if ($past(faulted[slot]))
                        assert(faulted[slot] && $stable({faults[slot],fault_sequences[slot]}));
                    if (!$past(apply_event && event_status == APPLIED)) begin
                        assert(occupied[slot][active_bank[slot]] ==
                               $past(occupied[slot][active_bank[slot]]));
                        for (integer index = 0; index < ORDERS; index++) begin
                            if (occupied[slot][active_bank[slot]][index])
                                assert(orders[slot][active_bank[slot]][index] ==
                                       $past(orders[slot][active_bank[slot]][index]));
                        end
                    end
                end
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            receipt_pending <= 0;
            receipt_status <= 0;
            receipt_slot <= 0;
            receipt_epoch <= 0;
            receipt_sequence <= 0;
            receipt_reference <= 0;
            receipt_type <= 0;
            receipt_remaining <= 0;
        end else begin
            if (receipt_ready)
                receipt_pending <= 0;
            if (live_fire) begin
                receipt_pending <= 1;
                receipt_status <= event_status;
                receipt_slot <= s_slot;
                receipt_epoch <= s_epoch;
                receipt_sequence <= event_sequence;
                receipt_reference <= result_ref;
                receipt_type <= event_type;
                receipt_remaining <= event_status == APPLIED && !live_reclaim ? updated.shares : '0;
            end
        end
    end

    wire lookup_key_ok = int'(lookup_slot) < SLOTS;
    wire [SLOT_W-1:0] lookup_key = lookup_key_ok ? SLOT_W'(lookup_slot) : '0;
    wire lookup_bank = active_bank[lookup_key];
    logic [2:0] lookup_status;
    logic [SIZE_W-1:0] match_count;
    order_t lookup_order;
    wire [31:0] inside_price;
    wire [SIZE_W-1:0] inside_count;
    wire [TOTAL_W-1:0] inside_shares;
    wire [ORDERS-1:0] inside_eligible, reference_matches;
    wire [32*ORDERS-1:0] prices_by_order, shares_by_order;

    for (genvar pos = 0; pos < ORDERS; pos++) begin : g_lookup_entry
        order_t inspected;
        assign inspected = orders[lookup_key][lookup_bank][pos];
        assign reference_matches[pos] = occupied[lookup_key][lookup_bank][pos] &&
                                        inspected.order_ref == lookup_reference;
        assign inside_eligible[pos] = lookup_level && occupied[lookup_key][lookup_bank][pos] &&
                                       inspected.locate == lookup_locate && inspected.side == lookup_side;
        assign prices_by_order[32*pos+:32] = inspected.price;
        assign shares_by_order[32*pos+:32] = inspected.shares;
    end

    mold_book_inside #(.ORDERS(ORDERS)) best_quote (
        .best_is_high(lookup_side == "B"), .eligible(inside_eligible),
        .prices(prices_by_order), .shares(shares_by_order),
        .price(inside_price), .total(inside_shares), .count(inside_count)
    );

    assign lookup_ready = !rst && (!query_pending || query_ready);
    assign query_valid = !rst && query_pending;

    always @* begin
        lookup_status = NOT_FOUND;
        match_count = 0;
        lookup_order = '0;

        if (!lookup_key_ok || (lookup_level && lookup_side != "B" && lookup_side != "S"))
            lookup_status = BAD_QUERY;
        else if (route_fenced[lookup_key])
            lookup_status = ROUTE_FENCED;
        else if (route_quarantined[lookup_key] || faulted[lookup_key])
            lookup_status = QUARANTINED;
        else if (!seeded[lookup_key])
            lookup_status = NO_SNAPSHOT;
        else begin
            if (lookup_level) begin
                match_count = inside_count;
            end else begin
                for (integer pos = 0; pos < ORDERS; pos++) begin
                    if (reference_matches[pos]) begin
                        lookup_order = orders[lookup_key][lookup_bank][pos];
                        match_count = 1;
                    end
                end
            end
            if (match_count != 0)
                lookup_status = FOUND;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            query_pending <= 0;
            query_tag <= 0;
            query_slot <= 0;
            query_level <= 0;
            query_status <= 0;
            query_epoch <= 0;
            query_sequence <= 0;
            query_book_size <= 0;
            query_order_count <= 0;
            query_reference <= 0;
            query_locate <= 0;
            query_side <= 0;
            query_price <= 0;
            query_shares <= 0;
            query_fault <= 0;
            query_fault_sequence <= 0;
        end else begin
            if (query_ready)
                query_pending <= 0;
            if (lookup_valid && lookup_ready) begin
                query_pending <= 1;
                query_tag <= lookup_tag;
                query_slot <= lookup_slot;
                query_level <= lookup_level;
                query_status <= lookup_status;
                query_epoch <= lookup_key_ok ? epochs[lookup_key] : '0;
                query_sequence <= lookup_key_ok ? sequences[lookup_key] : '0;
                query_book_size <= lookup_key_ok ? sizes[lookup_key] : '0;
                query_order_count <= match_count;
                query_reference <= lookup_order.order_ref;
                query_locate <= lookup_level && match_count != 0 ? lookup_locate : lookup_order.locate;
                query_side <= lookup_level && match_count != 0 ? lookup_side : lookup_order.side;
                query_price <= lookup_level && match_count != 0 ? inside_price : lookup_order.price;
                query_shares <= lookup_level && match_count != 0 ? inside_shares : TOTAL_W'(lookup_order.shares);
                query_fault <= lookup_key_ok ? faults[lookup_key] : '0;
                query_fault_sequence <= lookup_key_ok ? fault_sequences[lookup_key] : '0;
            end
        end
    end

`ifdef FORMAL_BOOK
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume(rst);
        if (started && !$past(rst) && !rst) begin
            if ($past(receipt_valid && !receipt_ready)) begin
                assert(receipt_valid);
                assert($stable({receipt_status,receipt_slot,receipt_epoch,receipt_sequence,
                                receipt_reference,receipt_type,receipt_remaining}));
            end
            if ($past(query_valid && !query_ready)) begin
                assert(query_valid);
                assert($stable({query_tag,query_slot,query_level,query_status,query_epoch,
                                query_sequence,query_book_size,query_order_count,query_reference,
                                query_locate,query_side,query_price,query_shares,query_fault,
                                query_fault_sequence}));
            end
            if (query_valid && query_status != FOUND)
                assert({query_order_count,query_reference,query_locate,query_side,query_price,query_shares} == 0);
            if (stage_publish)
                assert(!live_fire || s_slot != stage_slot);
            cover(stage_publish);
            cover(stage_active && stage_error != 0);
            cover(live_fire && event_status == BAD_SEQUENCE);
            cover(|book_faulted);
            cover(query_valid && query_status == FOUND && query_level);
            cover(receipt_valid && receipt_status == NON_BOOK);
        end
    end
`endif
endmodule

`default_nettype wire
