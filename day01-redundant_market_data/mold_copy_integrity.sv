`timescale 1ns/1ps
`default_nettype none

// A passive observer of one session's validated reorder admissions. Reports
// carry their original epoch through downstream stalls and reconfiguration.
module mold_copy_integrity #(
    parameter integer MESSAGE_BYTES = 64,
    parameter integer WINDOW = 8,
    parameter integer RETIRED = 16,
    parameter integer EPOCH_W = 16,
    parameter integer TICK_W = 48,
    parameter integer EVIDENCE_DEPTH = 4,
    localparam integer OFFSET_W = $clog2(MESSAGE_BYTES+1),
    localparam integer EVIDENCE_W = EPOCH_W + 156 + 2*TICK_W + 2*OFFSET_W
) (
    input wire clk, rst, clear_context,
    input wire [EPOCH_W-1:0] epoch,
    input wire [63:0] expected_sequence,
    input wire observe_store, observe_duplicate, observe_stale,
    input wire [1:0] observe_source,
    input wire [63:0] observe_sequence,
    input wire [15:0] observe_length,
    input wire [8*MESSAGE_BYTES-1:0] observe_body,

    output wire evidence_valid,
    input wire evidence_ready,
    output wire [EVIDENCE_W-1:0] evidence_data,
    input wire [3:0] stats_index,
    output logic [31:0] stats_data,
    output logic suspect
);
    localparam integer ENTRY_W = $clog2(WINDOW+RETIRED);
    localparam integer ENTRIES = 1 << ENTRY_W;
    localparam integer PTR_W = EVIDENCE_DEPTH>1 ? $clog2(EVIDENCE_DEPTH) : 1;
    localparam integer COUNT_W = $clog2(EVIDENCE_DEPTH+1);
    localparam logic [1:0] REPAIR=2'd2, NONE=2'd3;

    typedef struct packed {
        logic [EPOCH_W-1:0] epoch;
        logic [63:0] sequence_id;
        logic [1:0] source;
        logic [15:0] length;
        logic [TICK_W-1:0] tick;
    } origin_t;
    typedef struct packed {
        logic [1:0] source;
        logic [15:0] length;
        logic [TICK_W-1:0] tick;
    } live_t;

    logic [ENTRIES-1:0] history_valid, additional_live;
    origin_t entries [0:ENTRIES-1];
    live_t live_entries [0:ENTRIES-1];
    logic [2:0] sources [0:ENTRIES-1];
    logic [8*MESSAGE_BYTES-1:0] primary_bytes [0:ENTRIES-1];
    logic [8*MESSAGE_BYTES-1:0] alternate_bytes [0:ENTRIES-1];
    logic [TICK_W-1:0] clock_tick;
    logic [31:0] stored_count, resident_count, late_count, unknown_count;
    logic [31:0] canonical_equal, canonical_different, live_equal, live_different;
    logic [31:0] repair_count, repeat_count, epoch_dropped, lifetime_dropped;
    logic [31:0] max_live_skew, max_copy_skew, attempted_count;
    origin_t origin;
    live_t live_anchor;
    wire [ENTRY_W-1:0] target = ENTRY_W'(observe_sequence);
    assign origin = entries[target];
    assign live_anchor = live_entries[target];

    wire [63:0] age = expected_sequence-observe_sequence;
    wire source_known = observe_source != NONE;
    wire retained = !(observe_stale && (age == 0 || age > 64'(RETIRED)));
    wire known = history_valid[target] && retained && origin.epoch == epoch &&
                 origin.sequence_id == observe_sequence;
    wire [2:0] source_bit = 3'b001 << observe_source;
    wire repeat_source = known && (|(sources[target] & source_bit));
    wire alternate = origin.source == REPAIR;
    wire [1:0] live_source = alternate ? live_anchor.source : origin.source;
    wire [15:0] live_length = alternate ? live_anchor.length : origin.length;
    wire [TICK_W-1:0] live_tick = alternate ? live_anchor.tick : origin.tick;
    wire peer_valid = known && observe_source<REPAIR && (!alternate || additional_live[target]) &&
                      observe_source != live_source;
    wire learn_live = known && alternate && observe_source<REPAIR && !additional_live[target];
    wire [TICK_W-1:0] canonical_skew = clock_tick-origin.tick;
    wire [TICK_W-1:0] live_skew = clock_tick-live_tick;
    wire canonical_diff, live_diff;
    wire [OFFSET_W-1:0] canonical_offset, live_offset;
    wire [7:0] canonical_before, canonical_after, live_before, live_after;

    mold_byte_difference #(.BYTES(MESSAGE_BYTES)) compare_canonical (
        .a_length(origin.length), .b_length(observe_length),
        .a_body(primary_bytes[target]), .b_body(observe_body),
        .different(canonical_diff), .offset(canonical_offset),
        .a_byte(canonical_before), .b_byte(canonical_after)
    );
    mold_byte_difference #(.BYTES(MESSAGE_BYTES)) compare_live (
        .a_length(live_length), .b_length(observe_length),
        .a_body(alternate ? alternate_bytes[target] : primary_bytes[target]),
        .b_body(observe_body), .different(live_diff), .offset(live_offset),
        .a_byte(live_before), .b_byte(live_after)
    );

    logic [EVIDENCE_W-1:0] queue [0:EVIDENCE_DEPTH-1];
    logic [PTR_W-1:0] read_pointer, write_pointer;
    logic [COUNT_W-1:0] used;
    wire store = !rst && !clear_context && observe_store && source_known;
    wire compare = !rst && !clear_context && source_known && (observe_duplicate || observe_stale);
    wire out_fire = evidence_valid && evidence_ready;
    wire enqueue = compare && (used < COUNT_W'(EVIDENCE_DEPTH) || out_fire);
    wire loss = compare && !enqueue;
    wire [EVIDENCE_W-1:0] new_evidence = {
        epoch,observe_sequence,observe_source,known ? origin.source : NONE,
        peer_valid ? live_source : NONE,
        observe_stale,known,repeat_source,known && canonical_diff,peer_valid,peer_valid && live_diff,
        known ? origin.length : 16'd0,observe_length,peer_valid ? live_length : 16'd0,
        known ? canonical_skew : TICK_W'(0),peer_valid ? live_skew : TICK_W'(0),
        known ? canonical_offset : OFFSET_W'(0),peer_valid ? live_offset : OFFSET_W'(0),
        known ? canonical_before : 8'd0,known ? canonical_after : 8'd0,
        peer_valid ? live_before : 8'd0,peer_valid ? live_after : 8'd0
    };

    assign evidence_valid = !rst && used != 0;
    assign evidence_data = evidence_valid ? queue[read_pointer] : '0;

    function automatic logic [PTR_W-1:0] next_pointer(input logic [PTR_W-1:0] pointer);
        next_pointer = pointer == PTR_W'(EVIDENCE_DEPTH-1) ? '0 : pointer + 1'b1;
    endfunction

    function automatic logic [31:0] incr(input logic [31:0] value);
        incr = (&value) ? value : value + 1'b1;
    endfunction

    function automatic logic [31:0] bounded_skew(input logic [TICK_W-1:0] value);
        bounded_skew = value > (TICK_W>32 ? TICK_W : 32)'(32'hffffffff) ? 32'hffffffff : 32'(value);
    endfunction

    always_comb begin
        case (stats_index)
            0: stats_data = stored_count;
            1: stats_data = resident_count;
            2: stats_data = late_count;
            3: stats_data = unknown_count;
            4: stats_data = canonical_equal;
            5: stats_data = canonical_different;
            6: stats_data = live_equal;
            7: stats_data = live_different;
            8: stats_data = repair_count;
            9: stats_data = repeat_count;
            10: stats_data = epoch_dropped;
            11: stats_data = lifetime_dropped;
            12: stats_data = max_live_skew;
            13: stats_data = max_copy_skew;
            14: stats_data = attempted_count;
            default: stats_data = 32'(used);
        endcase
    end

    always_ff @(posedge clk) begin
        if (store) begin
            entries[target] <= {epoch,observe_sequence,observe_source,observe_length,clock_tick};
            primary_bytes[target] <= observe_body;
            sources[target] <= source_bit;
        end else if (compare && known) begin
            sources[target] <= sources[target] | source_bit;
            if (learn_live) begin
                live_entries[target] <= {observe_source,observe_length,clock_tick};
                alternate_bytes[target] <= observe_body;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst || clear_context) begin
            history_valid <= '0;
            additional_live <= '0;
        end else if (store) begin
            history_valid[target] <= 1;
            additional_live[target] <= 0;
        end else if (compare && learn_live) begin
            additional_live[target] <= 1;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {read_pointer,write_pointer,used,clock_tick,lifetime_dropped} <= '0;
        end else begin
            clock_tick <= clock_tick + 1'b1;
            if (enqueue) begin
                queue[write_pointer] <= new_evidence;
                write_pointer <= next_pointer(write_pointer);
            end
            if (out_fire)
                read_pointer <= next_pointer(read_pointer);
            case ({enqueue,out_fire})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: ;
            endcase
            if (loss)
                lifetime_dropped <= incr(lifetime_dropped);
        end
    end

    always_ff @(posedge clk) begin
        if (rst || clear_context) begin
            {stored_count,resident_count,late_count,unknown_count,canonical_equal,canonical_different,
             live_equal,live_different,repair_count,repeat_count,epoch_dropped,max_live_skew,
             max_copy_skew,attempted_count,suspect} <= '0;
        end else begin
            if (store)
                stored_count <= incr(stored_count);
            if ((store || compare) && observe_source == REPAIR)
                repair_count <= incr(repair_count);
            if (compare) begin
                attempted_count <= incr(attempted_count);
                if (!known)
                    unknown_count <= incr(unknown_count);
                else begin
                    if (observe_stale)
                        late_count <= incr(late_count);
                    else
                        resident_count <= incr(resident_count);
                    if (canonical_diff)
                        canonical_different <= incr(canonical_different);
                    else
                        canonical_equal <= incr(canonical_equal);
                    if (repeat_source)
                        repeat_count <= incr(repeat_count);
                    if (!repeat_source && bounded_skew(canonical_skew) > max_copy_skew)
                        max_copy_skew <= bounded_skew(canonical_skew);
                    if (peer_valid) begin
                        if (live_diff) begin
                            live_different <= incr(live_different);
                            suspect <= 1;
                        end else begin
                            live_equal <= incr(live_equal);
                        end
                        if (!repeat_source && bounded_skew(live_skew) > max_live_skew)
                            max_live_skew <= bounded_skew(live_skew);
                    end
                end
            end
            if (loss)
                epoch_dropped <= incr(epoch_dropped);
        end
    end

`ifdef FORMAL_COPY_INTEGRITY
    logic initialized = 0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        assume($onehot0({observe_store,observe_duplicate,observe_stale}));
        assume(observe_length <= 16'(MESSAGE_BYTES));

        if (initialized && !rst && !$past(rst)) begin
            assert(used <= COUNT_W'(EVIDENCE_DEPTH));
            if ($past(evidence_valid && !evidence_ready)) begin
                assert(evidence_valid);
                assert($stable(evidence_data));
            end
            if ($past(clear_context)) begin
                assert(!suspect);
                assert(lifetime_dropped == $past(lifetime_dropped));
            end
            if ($past(loss))
                assert(lifetime_dropped == incr($past(lifetime_dropped)));
            if (compare && known) begin
                assert(origin.sequence_id == observe_sequence);
                assert(origin.epoch == epoch);
                if (observe_stale)
                    assert(age != 0 && age <= 64'(RETIRED));
            end
            if (compare && peer_valid) begin
                assert(observe_source < REPAIR);
                assert(live_source < REPAIR && live_source != observe_source);
                assert(known);
            end
            if (compare && !known) begin
                assert(!peer_valid);
                assert(!repeat_source);
            end
            cover(compare && peer_valid && live_diff && observe_stale);
            cover(compare && peer_valid && live_diff && origin.source == REPAIR);
            cover(clear_context && evidence_valid && !evidence_ready);
            cover(loss && used == COUNT_W'(EVIDENCE_DEPTH));
        end
    end
`endif
endmodule

`default_nettype wire
