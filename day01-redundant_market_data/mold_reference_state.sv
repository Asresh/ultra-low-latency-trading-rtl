`timescale 1ns/1ps
`default_nettype none

// This observer shares the restored book's ordered event handshake. It has no
// feedback to the receiver and cannot stall or quarantine the displayed book.
module mold_reference_state #(
    parameter integer SLOTS = 3,
    parameter integer EPOCH_W = 16,
    parameter integer ENTRIES = 8,
    parameter logic [SLOTS-1:0] FILTER_SLOTS = '0,
    parameter logic [16*SLOTS*ENTRIES-1:0] SUBSCRIPTION_LOCATES = '0,
    localparam integer KEY_W = $clog2(SLOTS+1)
) (
    input wire clk, rst,
    input wire seed_valid,
    input wire [KEY_W-1:0] seed_slot,
    input wire [EPOCH_W-1:0] seed_epoch,
    input wire [63:0] seed_sequence,
    input wire observe,
    input wire [KEY_W-1:0] s_slot,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [587:0] s_data,
    input wire [SLOTS-1:0] book_available, book_faulted, route_quarantined,
    output wire [SLOTS-1:0] reference_faulted,

    input wire ref_lookup_valid,
    output wire ref_lookup_ready,
    input wire [31:0] ref_lookup_tag,
    input wire [KEY_W-1:0] ref_lookup_slot,
    input wire [EPOCH_W-1:0] ref_lookup_epoch,
    input wire [15:0] ref_lookup_locate,
    input wire [7:0] ref_lookup_market,

    output wire ref_query_valid,
    input wire ref_query_ready,
    output wire [31:0] ref_query_tag,
    output wire [KEY_W-1:0] ref_query_slot,
    output wire [15:0] ref_query_locate,
    output wire [7:0] ref_query_market,
    output wire [2:0] ref_query_status,
    output wire [EPOCH_W-1:0] ref_query_epoch,
    output wire [63:0] ref_query_next_sequence,
    output wire ref_query_regular_eligible, ref_query_day_start,
    output wire [63:0] ref_query_symbol,
    output wire [2:0] ref_query_present,
    output wire [159:0] ref_query_directory,
    output wire [47:0] ref_query_action,
    output wire [7:0] ref_query_sho,
    output wire [2:0] ref_query_halt_known, ref_query_halt_observed, ref_query_halted,
    output wire [7:0] ref_query_system, ref_query_breach,
    output wire [63:0] ref_query_system_sequence, ref_query_breach_sequence,
    output wire [63:0] ref_query_directory_sequence, ref_query_action_sequence,
    output wire [63:0] ref_query_sho_sequence,
    output wire [191:0] ref_query_halt_sequences,
    output wire [2:0] ref_query_fault,
    output wire [63:0] ref_query_fault_sequence
);
    localparam logic [2:0] FOUND = 0, MISS = 1, UNSEEDED = 2, BOOK_UNAVAILABLE = 3,
                           FAULTED = 4, INVALID = 5, EPOCH_MISMATCH = 6, UNSUBSCRIBED = 7;
    localparam logic [2:0] BAD_WIRE = 1, IDENTITY = 2, FULL = 3, CONTINUITY = 4;
    localparam integer ENTRY_W = ENTRIES > 1 ? $clog2(ENTRIES) : 1;

    typedef struct packed {
        logic [15:0] locate;
        logic [63:0] symbol;
        logic [2:0] present;
        logic [159:0] directory;
        logic [47:0] trading_action;
        logic [7:0] sho;
        logic [2:0] halt_seen, halted;
        logic [63:0] directory_sequence, action_sequence, sho_sequence;
        logic [191:0] halt_sequences;
    } row_t;

    typedef struct packed {
        logic [2:0] status;
        logic [EPOCH_W-1:0] epoch;
        logic [63:0] next_sequence;
        logic regular_eligible, day_start;
        logic [63:0] symbol;
        logic [2:0] present;
        logic [159:0] directory;
        logic [47:0] trading_action;
        logic [7:0] sho;
        logic [2:0] halt_known, halt_observed, halted;
        logic [7:0] system_event, breach;
        logic [63:0] system_sequence, breach_sequence;
        logic [63:0] directory_sequence, action_sequence, sho_sequence;
        logic [191:0] halt_sequences;
        logic [2:0] fault;
        logic [63:0] fault_sequence;
    } state_t;

    function automatic logic [2:0] market_bit(input logic [7:0] market);
        case (market)
            "Q": market_bit = 3'b001;
            "B": market_bit = 3'b010;
            "X": market_bit = 3'b100;
            default: market_bit = '0;
        endcase
    endfunction

    wire [1:0] event_result = s_data[587:586], event_sequence_status = s_data[585:584];
    wire [63:0] event_sequence = s_data[583:520], event_expected = s_data[519:456];
    wire [7:0] event_type = s_data[455:448];
    wire [15:0] event_locate = s_data[447:432];
    wire [63:0] event_symbol = s_data[199:136];
    wire [159:0] event_value = s_data[367:208];
    wire [7:0] event_code = event_value[159:152];
    wire [2:0] event_market = market_bit(event_code);
    wire stock_event = event_type == "R" || event_type == "H" ||
                       event_type == "Y" || event_type == "h";
    wire reference_event = stock_event || event_type == "S" || event_type == "W";
    wire [2:0] requested_market = market_bit(ref_lookup_market);
    wire lookup_address_ok = int'(ref_lookup_slot) < SLOTS &&
                             ref_lookup_locate != 0 && requested_market != 0;
    wire [207:0] unused_event_fields = {s_data[431:368], s_data[207:200], s_data[135:0]};

    state_t query_candidate, reply;
    wire [$bits(state_t)-1:0] slot_responses [SLOTS];
    logic query_pending;
    logic [31:0] saved_tag;
    logic [KEY_W-1:0] saved_slot;
    logic [15:0] saved_locate;
    logic [7:0] saved_market;

    assign ref_lookup_ready = !rst && (!query_pending || ref_query_ready);
    assign ref_query_valid = !rst && query_pending;
    assign {ref_query_tag, ref_query_slot, ref_query_locate, ref_query_market} =
        {saved_tag, saved_slot, saved_locate, saved_market};
    assign {ref_query_status, ref_query_epoch, ref_query_next_sequence,
            ref_query_regular_eligible, ref_query_day_start, ref_query_symbol, ref_query_present,
            ref_query_directory, ref_query_action, ref_query_sho, ref_query_halt_known,
            ref_query_halt_observed, ref_query_halted, ref_query_system, ref_query_breach, ref_query_system_sequence,
            ref_query_breach_sequence, ref_query_directory_sequence, ref_query_action_sequence,
            ref_query_sho_sequence, ref_query_halt_sequences, ref_query_fault,
            ref_query_fault_sequence} = reply;

    always @* begin
        query_candidate = '0;
        query_candidate.status = INVALID;
        if (lookup_address_ok)
            query_candidate = slot_responses[ref_lookup_slot];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            query_pending <= 0;
            saved_tag <= 0;
            saved_slot <= 0;
            saved_locate <= 0;
            saved_market <= 0;
            reply <= '0;
        end else if (ref_lookup_ready) begin
            query_pending <= ref_lookup_valid;
            if (ref_lookup_valid) begin
                saved_tag <= ref_lookup_tag;
                saved_slot <= ref_lookup_slot;
                saved_locate <= ref_lookup_locate;
                saved_market <= ref_lookup_market;
                reply <= query_candidate;
            end
        end
    end

`ifdef FORMAL_REFERENCE
    logic formal_seen = 0;
    always @(posedge clk) begin
        formal_seen <= 1;
        if (!formal_seen)
            assume(rst);
    end
`endif

    for (genvar slot = 0; slot < SLOTS; slot++) begin : g_slot
        localparam logic [KEY_W-1:0] SLOT = KEY_W'(slot);
        logic [ENTRIES-1:0] occupied;
        row_t rows [ENTRIES];
        logic seeded, consumed, day_start;
        logic [EPOCH_W-1:0] epoch;
        logic [63:0] next_sequence;
        logic [7:0] system_event, breach;
        logic [63:0] system_sequence, breach_sequence;
        logic [2:0] fault;
        logic [63:0] fault_sequence;

        wire install = seed_valid && seed_slot == SLOT;
        wire receive_event = observe && s_slot == SLOT && seeded &&
                             !book_faulted[slot] && !route_quarantined[slot];
        wire in_order = s_epoch == epoch && event_sequence_status == 0 &&
                        event_expected == event_sequence && event_sequence == next_sequence;
        wire [2:0] allowed_halt_mask = day_start ? 3'b111 : 3'b000;
        logic found, vacant, symbol_alias, lookup_hit;
        logic event_subscribed, lookup_subscribed;
        logic [ENTRY_W-1:0] event_index, free_index, write_index;
        row_t event_row, write_row, query_row;
        state_t latest;
        wire [15:0] unused_query_locate = query_row.locate;

        assign reference_faulted[slot] = !rst && fault != 0;
        assign slot_responses[slot] = latest;

        always @* begin
            found = 0;
            vacant = 0;
            symbol_alias = 0;
            event_index = 0;
            free_index = 0;
            event_row = '0;
            lookup_hit = 0;
            query_row = '0;
            event_subscribed = !FILTER_SLOTS[slot];
            lookup_subscribed = !FILTER_SLOTS[slot];
            for (integer entry = 0; entry < ENTRIES; entry++) begin
                row_t candidate;
                logic [15:0] subscribed_locate;
                candidate = rows[entry];
                subscribed_locate = SUBSCRIPTION_LOCATES[16*(slot*ENTRIES+entry) +: 16];
                if (subscribed_locate != 0) begin
                    if (subscribed_locate == event_locate)
                        event_subscribed = 1;
                    if (subscribed_locate == ref_lookup_locate)
                        lookup_subscribed = 1;
                end
                if (occupied[entry]) begin
                    if (candidate.locate == event_locate) begin
                        found = 1;
                        event_index = ENTRY_W'(entry);
                        event_row = candidate;
                    end else if (candidate.symbol == event_symbol)
                        symbol_alias = 1;
                    if (candidate.locate == ref_lookup_locate) begin
                        lookup_hit = 1;
                        query_row = candidate;
                    end
                end else if (!vacant) begin
                    vacant = 1;
                    free_index = ENTRY_W'(entry);
                end
            end
        end

        always @* begin
            write_index = found ? event_index : free_index;
            write_row = event_row;
            write_row.locate = event_locate;
            write_row.symbol = event_symbol;
            case (event_type)
                "R": begin
                    write_row.present[0] = 1;
                    write_row.directory = event_value;
                    write_row.directory_sequence = event_sequence;
                end
                "H": begin
                    write_row.present[1] = 1;
                    write_row.trading_action = event_value[159:112];
                    write_row.action_sequence = event_sequence;
                end
                "Y": begin
                    write_row.present[2] = 1;
                    write_row.sho = event_code;
                    write_row.sho_sequence = event_sequence;
                end
                "h": begin
                    write_row.halt_seen = event_row.halt_seen | event_market;
                    if (event_value[151:144] == "H")
                        write_row.halted = event_row.halted | event_market;
                    else
                        write_row.halted = event_row.halted & ~event_market;
                    case (event_market)
                        3'b001: write_row.halt_sequences[63:0] = event_sequence;
                        3'b010: write_row.halt_sequences[127:64] = event_sequence;
                        3'b100: write_row.halt_sequences[191:128] = event_sequence;
                        default: begin end
                    endcase
                end
                default: begin end
            endcase
        end

        always @* begin
            latest = '0;
            latest.epoch = epoch;
            latest.next_sequence = next_sequence;
            latest.fault = fault;
            latest.fault_sequence = fault_sequence;
            if (!seeded)
                latest.status = UNSEEDED;
            else if (ref_lookup_epoch != epoch)
                latest.status = EPOCH_MISMATCH;
            else if (fault != 0)
                latest.status = FAULTED;
            else if (!book_available[slot] || install)
                latest.status = BOOK_UNAVAILABLE;
            else if (!lookup_subscribed)
                latest.status = UNSUBSCRIBED;
            else begin
                latest.status = lookup_hit ? FOUND : MISS;
                latest.day_start = day_start;
                latest.system_event = system_event;
                latest.system_sequence = system_sequence;
                latest.breach = breach;
                latest.breach_sequence = breach_sequence;
                if (lookup_hit) begin
                    latest.symbol = query_row.symbol;
                    latest.present = query_row.present;
                    latest.directory = query_row.directory;
                    latest.trading_action = query_row.trading_action;
                    latest.sho = query_row.sho;
                    latest.halt_known = query_row.halt_seen | allowed_halt_mask;
                    latest.halt_observed = query_row.halt_seen;
                    latest.halted = query_row.halted;
                    latest.directory_sequence = query_row.directory_sequence;
                    latest.action_sequence = query_row.action_sequence;
                    latest.sho_sequence = query_row.sho_sequence;
                    latest.halt_sequences = query_row.halt_sequences;
                    latest.regular_eligible = system_event == "Q" && breach == 0 &&
                        query_row.present[0] && query_row.directory[79:72] == "P" &&
                        query_row.present[1] && query_row.trading_action[47:40] == "T" &&
                        (((query_row.halt_seen | allowed_halt_mask) & requested_market) != 0) &&
                        ((query_row.halted & requested_market) == 0);
                end
            end
        end

        always_ff @(posedge clk) begin
            if (rst || install) begin
                occupied <= '0;
                seeded <= !rst;
                consumed <= 0;
                day_start <= 0;
                epoch <= rst ? '0 : seed_epoch;
                next_sequence <= rst ? '0 : seed_sequence;
                system_event <= '0;
                system_sequence <= '0;
                breach <= '0;
                breach_sequence <= '0;
                fault <= '0;
                fault_sequence <= '0;
            end else if (receive_event) begin
                if (in_order) begin
                    consumed <= 1;
                    next_sequence <= next_sequence + 64'd1;
                end
                if (fault == 0) begin
                    if (!in_order || (event_result == 3 && !reference_event)) begin
                        fault <= CONTINUITY;
                        fault_sequence <= event_sequence;
                    end else if (reference_event) begin
                        if (event_result != 3) begin
                            fault <= BAD_WIRE;
                            fault_sequence <= event_sequence;
                        end else if (event_type == "S") begin
                            system_event <= event_code;
                            system_sequence <= event_sequence;
                            // A partial seed does not establish an absence of halt updates.
                            if (!consumed && event_code == "O")
                                day_start <= 1;
                        end else if (event_type == "W") begin
                            breach <= event_code;
                            breach_sequence <= event_sequence;
                        end else if (symbol_alias || (found && event_row.symbol != event_symbol)) begin
                            fault <= IDENTITY;
                            fault_sequence <= event_sequence;
                        end else if (event_subscribed) begin
                            if (!found && !vacant) begin
                                fault <= FULL;
                                fault_sequence <= event_sequence;
                            end else begin
                                occupied[write_index] <= 1;
                                rows[write_index] <= write_row;
                            end
                        end
                    end
                end
            end
        end

`ifndef SYNTHESIS
        initial if (ENTRIES < 1) $fatal(1, "reference state depth must be positive");
`endif
`ifdef FORMAL_REFERENCE
        always @(posedge clk) begin
            if (formal_seen && !$past(rst) && !rst) begin
                assert((latest.status == FOUND) || !latest.regular_eligible);
                if ($past(install)) begin
                    assert(occupied == 0 && fault == 0 && !day_start);
                    assert(epoch == $past(seed_epoch) && next_sequence == $past(seed_sequence));
                end else begin
                    if ($past(fault) != 0)
                        assert({fault, fault_sequence} == $past({fault, fault_sequence}));
                    if ($past(receive_event && in_order))
                        assert(next_sequence == $past(next_sequence) + 64'd1);
                    else
                        assert(next_sequence == $past(next_sequence));
                    if (!$past(receive_event))
                        assert(occupied == $past(occupied));
                end
                if (latest.regular_eligible) begin
                    assert(latest.system_event == "Q" && latest.breach == 0);
                    assert((latest.halt_known & requested_market) != 0);
                    assert((latest.halted & requested_market) == 0);
                end
                cover(latest.regular_eligible);
                if (!$past(install) &&
                    $past(receive_event && in_order && fault == 0 && stock_event &&
                          event_result == 3 && !event_subscribed && !symbol_alias))
                    assert(occupied == $past(occupied));
                if (!FILTER_SLOTS[slot])
                    cover(fault == FULL);
                cover(fault == IDENTITY);
                cover(fault == BAD_WIRE);
            end
        end
`endif
    end

`ifdef FORMAL_REFERENCE
    always @(posedge clk) begin
        if (formal_seen && !$past(rst) && !rst && $past(ref_query_valid && !ref_query_ready)) begin
            assert(ref_query_valid);
            assert({saved_tag, saved_slot, saved_locate, saved_market, reply} ==
                   $past({saved_tag, saved_slot, saved_locate, saved_market, reply}));
        end
    end
`endif
endmodule

`default_nettype wire
