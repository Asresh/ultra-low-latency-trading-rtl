`timescale 1ns/1ps
`default_nettype none

// Atomically book a descriptor and byte budget from both a lane and its
// port. The adapter returns cumulative progress in either dimension.
module vector_credit_gate #(
    parameter integer LANES = 3,
    parameter integer SLOTS = 9,
    parameter integer DESC_W = 6,
    parameter integer BYTE_W = 12,
    parameter integer GEN_W = 12,
    parameter integer RUN_W = 12,
    parameter integer DATA_W = 64,
    parameter logic [DESC_W-1:0] PORT_DESCRIPTORS = DESC_W'(12),
    parameter logic [BYTE_W-1:0] PORT_BYTES = BYTE_W'(2048),
    parameter logic [LANES*DESC_W-1:0] LANE_DESCRIPTORS = {LANES{DESC_W'(6)}},
    parameter logic [LANES*BYTE_W-1:0] LANE_BYTES = {LANES{BYTE_W'(1024)}},
    localparam integer LANE_W = $clog2(LANES+1),
    localparam integer SLOT_W = $clog2(SLOTS+1)
) (
    input wire clk,
    input wire rst,

    input wire s_valid,
    output wire s_ready,
    input wire [SLOT_W-1:0] s_slot,
    input wire [LANE_W-1:0] s_lane,
    input wire [RUN_W-1:0] s_run,
    input wire [DESC_W-1:0] s_descriptors,
    input wire [BYTE_W-1:0] s_bytes,
    input wire [15:0] s_tag,
    input wire [DATA_W-1:0] s_payload,

    output wire g_valid,
    input wire g_ready,
    output logic [2:0] g_status,
    output logic [SLOT_W-1:0] g_slot,
    output logic [LANE_W-1:0] g_lane,
    output logic [RUN_W-1:0] g_run,
    output logic [GEN_W-1:0] g_generation,
    output logic [DESC_W-1:0] g_descriptors,
    output logic [BYTE_W-1:0] g_bytes,
    output logic [15:0] g_tag,
    output logic [DATA_W-1:0] g_payload,
    output logic [3:0] g_blocked,

    input wire r_valid,
    output wire r_ready,
    input wire [SLOT_W-1:0] r_slot,
    input wire [RUN_W-1:0] r_run,
    input wire [GEN_W-1:0] r_generation,
    input wire [1:0] r_mask,
    input wire [DESC_W-1:0] r_descriptor_total,
    input wire [BYTE_W-1:0] r_byte_total,
    input wire [15:0] r_tag,
    output wire a_valid,
    input wire a_ready,
    output logic [2:0] a_status,
    output logic [SLOT_W-1:0] a_slot,
    output logic [RUN_W-1:0] a_run,
    output logic [GEN_W-1:0] a_generation,
    output logic [15:0] a_tag,
    output logic [DESC_W-1:0] a_released_descriptors,
    output logic [BYTE_W-1:0] a_released_bytes,
    output logic a_closed,

    output logic [DESC_W-1:0] used_port_descriptors,
    output logic [BYTE_W-1:0] used_port_bytes,
    output wire [LANES*DESC_W-1:0] used_lane_descriptors,
    output wire [LANES*BYTE_W-1:0] used_lane_bytes,
    output logic [SLOTS-1:0] active_slots,
    output wire [SLOTS-1:0] bookable_slots,exhausted_slots,
    output wire [DESC_W-1:0] effective_port_descriptors,
    output wire [BYTE_W-1:0] effective_port_bytes,
    output wire [LANES*DESC_W-1:0] effective_lane_descriptors,
    output wire [LANES*BYTE_W-1:0] effective_lane_bytes
);

    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W;
    wire [ROW_W-1:0] unused_inspect_row;
    vector_credit_ledger_core #(
        .LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),.GEN_W(GEN_W),.RUN_W(RUN_W),
        .DATA_W(DATA_W),.PORT_DESCRIPTORS(PORT_DESCRIPTORS),.PORT_BYTES(PORT_BYTES),
        .LANE_DESCRIPTORS(LANE_DESCRIPTORS),.LANE_BYTES(LANE_BYTES)
    ) core (.inspect_slot(SLOT_W'(0)),.inspect_row(unused_inspect_row),.*);
endmodule

/* verilator lint_off DECLFILENAME */
module vector_credit_ledger_core #(
    parameter integer LANES = 3,
    parameter integer SLOTS = 9,
    parameter integer DESC_W = 6,
    parameter integer BYTE_W = 12,
    parameter integer GEN_W = 12,
    parameter integer RUN_W = 12,
    parameter integer DATA_W = 64,
    parameter logic [DESC_W-1:0] PORT_DESCRIPTORS = DESC_W'(12),
    parameter logic [BYTE_W-1:0] PORT_BYTES = BYTE_W'(2048),
    parameter logic [LANES*DESC_W-1:0] LANE_DESCRIPTORS = {LANES{DESC_W'(6)}},
    parameter logic [LANES*BYTE_W-1:0] LANE_BYTES = {LANES{BYTE_W'(1024)}},
    localparam integer LANE_W = $clog2(LANES+1),
    localparam integer SLOT_W = $clog2(SLOTS+1),
    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W
) (
    input wire clk,
    input wire rst,

    input wire s_valid,
    output wire s_ready,
    input wire [SLOT_W-1:0] s_slot,
    input wire [LANE_W-1:0] s_lane,
    input wire [RUN_W-1:0] s_run,
    input wire [DESC_W-1:0] s_descriptors,
    input wire [BYTE_W-1:0] s_bytes,
    input wire [15:0] s_tag,
    input wire [DATA_W-1:0] s_payload,

    output wire g_valid,
    input wire g_ready,
    output logic [2:0] g_status,
    output logic [SLOT_W-1:0] g_slot,
    output logic [LANE_W-1:0] g_lane,
    output logic [RUN_W-1:0] g_run,
    output logic [GEN_W-1:0] g_generation,
    output logic [DESC_W-1:0] g_descriptors,
    output logic [BYTE_W-1:0] g_bytes,
    output logic [15:0] g_tag,
    output logic [DATA_W-1:0] g_payload,
    output logic [3:0] g_blocked,

    input wire r_valid,
    output wire r_ready,
    input wire [SLOT_W-1:0] r_slot,
    input wire [RUN_W-1:0] r_run,
    input wire [GEN_W-1:0] r_generation,
    input wire [1:0] r_mask,
    input wire [DESC_W-1:0] r_descriptor_total,
    input wire [BYTE_W-1:0] r_byte_total,
    input wire [15:0] r_tag,
    output wire a_valid,
    input wire a_ready,
    output logic [2:0] a_status,
    output logic [SLOT_W-1:0] a_slot,
    output logic [RUN_W-1:0] a_run,
    output logic [GEN_W-1:0] a_generation,
    output logic [15:0] a_tag,
    output logic [DESC_W-1:0] a_released_descriptors,
    output logic [BYTE_W-1:0] a_released_bytes,
    output logic a_closed,

    output logic [DESC_W-1:0] used_port_descriptors,
    output logic [BYTE_W-1:0] used_port_bytes,
    output wire [LANES*DESC_W-1:0] used_lane_descriptors,
    output wire [LANES*BYTE_W-1:0] used_lane_bytes,
    output logic [SLOTS-1:0] active_slots,
    output wire [SLOTS-1:0] bookable_slots,exhausted_slots,
    output wire [DESC_W-1:0] effective_port_descriptors,
    output wire [BYTE_W-1:0] effective_port_bytes,
    output wire [LANES*DESC_W-1:0] effective_lane_descriptors,
    output wire [LANES*BYTE_W-1:0] effective_lane_bytes,
    input wire [SLOT_W-1:0] inspect_slot,
    output wire [ROW_W-1:0] inspect_row
);
    localparam integer SLOT_INDEX_W = SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer LANE_INDEX_W = LANES>1 ? $clog2(LANES) : 1;
    localparam logic [2:0] GRANTED = 0, BAD_REQUEST = 1, OCCUPIED = 2, EXHAUSTED = 3, NO_CREDIT = 4;
    localparam logic [2:0] APPLIED = 0, BAD_RETURN = 1, STALE_RETURN = 2, REGRESSED = 3,
                           TOO_LARGE = 4, NO_CHANGE = 5;

    logic pending_grant, pending_ack;
    logic [SLOTS-1:0] published;
    logic [LANE_INDEX_W-1:0] owner [0:SLOTS-1];
    logic [RUN_W-1:0] run_id [0:SLOTS-1];
    logic [GEN_W-1:0] generations [0:SLOTS-1];
    logic [DESC_W-1:0] allocated_d [0:SLOTS-1], progress_d [0:SLOTS-1];
    logic [BYTE_W-1:0] allocated_b [0:SLOTS-1], progress_b [0:SLOTS-1];

    logic [DESC_W-1:0] lane_d [0:LANES-1];
    logic [BYTE_W-1:0] lane_b [0:LANES-1];

    wire inspect_legal=int'(inspect_slot)<SLOTS;
    wire [SLOT_INDEX_W-1:0] inspect_at=inspect_legal ? SLOT_INDEX_W'(inspect_slot) : '0;
    wire inspect_active=inspect_legal && active_slots[inspect_at];
    assign inspect_row=inspect_active ?
        {1'b1,published[inspect_at],LANE_W'(owner[inspect_at]),run_id[inspect_at],generations[inspect_at],
         allocated_d[inspect_at],allocated_b[inspect_at],progress_d[inspect_at],progress_b[inspect_at]} :
        {1'b0,1'b0,LANE_W'(0),RUN_W'(0),inspect_legal ? generations[inspect_at] : GEN_W'(0),
         DESC_W'(0),BYTE_W'(0),DESC_W'(0),BYTE_W'(0)};

    assign g_valid = !rst && pending_grant;
    assign s_ready = !rst && (!pending_grant || g_ready);
    assign a_valid = !rst && pending_ack;
    assign r_ready = !rst && (!pending_ack || a_ready);

    wire legal_return = int'(r_slot)<SLOTS && r_mask!=0 &&
                        (r_mask[0] || r_descriptor_total==0) && (r_mask[1] || r_byte_total==0);
    wire [SLOT_INDEX_W-1:0] return_slot = legal_return ? SLOT_INDEX_W'(r_slot) : '0;
    wire [LANE_INDEX_W-1:0] return_lane = owner[return_slot];
    wire grant_transfer = g_valid && g_ready && g_status==GRANTED;
    wire return_known = published[return_slot] || (grant_transfer && g_slot==r_slot);
    wire live_return = active_slots[return_slot] && return_known && run_id[return_slot]==r_run &&
                       generations[return_slot]==r_generation;
    wire [DESC_W-1:0] next_d = r_mask[0] ? r_descriptor_total : progress_d[return_slot];
    wire [BYTE_W-1:0] next_b = r_mask[1] ? r_byte_total : progress_b[return_slot];
    wire too_large = next_d>allocated_d[return_slot] || next_b>allocated_b[return_slot];
    wire regressed = next_d<progress_d[return_slot] || next_b<progress_b[return_slot];
    wire no_change = next_d==progress_d[return_slot] && next_b==progress_b[return_slot];
    wire [2:0] return_status = !legal_return ? BAD_RETURN : !live_return ? STALE_RETURN :
                              too_large ? TOO_LARGE : regressed ? REGRESSED :
                              no_change ? NO_CHANGE : APPLIED;
    wire take_return = r_valid && r_ready;
    wire refund = take_return && return_status==APPLIED;
    wire retire = refund && next_d==allocated_d[return_slot] && next_b==allocated_b[return_slot];
    wire [DESC_W-1:0] release_d = refund ? next_d-progress_d[return_slot] : '0;
    wire [BYTE_W-1:0] release_b = refund ? next_b-progress_b[return_slot] : '0;

    wire legal_request = int'(s_slot)<SLOTS && int'(s_lane)<LANES &&
                         s_descriptors!=0 && s_bytes!=0 && s_run!=0;
    wire [SLOT_INDEX_W-1:0] request_slot = legal_request ? SLOT_INDEX_W'(s_slot) : '0;
    wire [LANE_INDEX_W-1:0] request_lane = legal_request ? LANE_INDEX_W'(s_lane) : '0;
    wire same_lane = return_lane==request_lane;
    wire request_slot_busy = active_slots[request_slot] && !(retire && return_slot==request_slot);
    wire [DESC_W-1:0] port_after_d = used_port_descriptors-release_d;
    wire [BYTE_W-1:0] port_after_b = used_port_bytes-release_b;
    assign effective_port_descriptors = PORT_DESCRIPTORS-port_after_d;
    assign effective_port_bytes = PORT_BYTES-port_after_b;
    wire [DESC_W-1:0] lane_after_d = lane_d[request_lane]-(same_lane ? release_d : DESC_W'(0));
    wire [BYTE_W-1:0] lane_after_b = lane_b[request_lane]-(same_lane ? release_b : BYTE_W'(0));
    wire [3:0] scope_block = {
        ({1'b0,lane_after_b}+{1'b0,s_bytes}) > {1'b0,LANE_BYTES[BYTE_W*request_lane+:BYTE_W]},
        ({1'b0,lane_after_d}+{1'b0,s_descriptors}) > {1'b0,LANE_DESCRIPTORS[DESC_W*request_lane+:DESC_W]},
        ({1'b0,port_after_b}+{1'b0,s_bytes}) > {1'b0,PORT_BYTES},
        ({1'b0,port_after_d}+{1'b0,s_descriptors}) > {1'b0,PORT_DESCRIPTORS}
    };
    wire [2:0] booking_status = !legal_request ? BAD_REQUEST : request_slot_busy ? OCCUPIED :
                                (&generations[request_slot]) ? EXHAUSTED :
                                (|scope_block) ? NO_CREDIT : GRANTED;
    wire take_request = s_valid && s_ready;
    wire book = take_request && booking_status==GRANTED;
    wire [GEN_W-1:0] next_generation = generations[request_slot]+1'b1;

    for (genvar lane = 0; lane < LANES; lane = lane + 1) begin : g_ledger
        localparam logic [LANE_INDEX_W-1:0] INDEX = LANE_INDEX_W'(lane);
        wire here_refund = refund && return_lane==INDEX;
        wire here_book = book && request_lane==INDEX;
        assign used_lane_descriptors[DESC_W*lane+:DESC_W] = lane_d[lane];
        assign used_lane_bytes[BYTE_W*lane+:BYTE_W] = lane_b[lane];
        assign effective_lane_descriptors[DESC_W*lane+:DESC_W] =
            LANE_DESCRIPTORS[DESC_W*lane+:DESC_W]-lane_d[lane]+(here_refund ? release_d : DESC_W'(0));
        assign effective_lane_bytes[BYTE_W*lane+:BYTE_W] =
            LANE_BYTES[BYTE_W*lane+:BYTE_W]-lane_b[lane]+(here_refund ? release_b : BYTE_W'(0));
        always_ff @(posedge clk) begin
            if (rst)
                {lane_d[lane],lane_b[lane]} <= '0;
            else begin
                lane_d[lane] <= lane_d[lane]-(here_refund ? release_d : DESC_W'(0))+
                                (here_book ? s_descriptors : DESC_W'(0));
                lane_b[lane] <= lane_b[lane]-(here_refund ? release_b : BYTE_W'(0))+
                                (here_book ? s_bytes : BYTE_W'(0));
            end
        end
    end

    for (genvar slot = 0; slot < SLOTS; slot = slot + 1) begin : g_slots
        localparam logic [SLOT_INDEX_W-1:0] INDEX = SLOT_INDEX_W'(slot);
        assign exhausted_slots[slot] = &generations[slot];
        assign bookable_slots[slot] = !rst && !exhausted_slots[slot] &&
                                     (!active_slots[slot] || (retire && return_slot==INDEX));
        always_ff @(posedge clk) begin
            if (rst) begin
                {active_slots[slot],published[slot],owner[slot],run_id[slot],generations[slot],
                 allocated_d[slot],allocated_b[slot],progress_d[slot],progress_b[slot]} <= '0;
            end else begin
                if (grant_transfer && g_slot==SLOT_W'(slot))
                    published[slot] <= 1;
                if (book && request_slot==INDEX) begin
                    {active_slots[slot],published[slot]} <= 2'b10;
                    {owner[slot],run_id[slot],generations[slot]} <= {request_lane,s_run,next_generation};
                    {allocated_d[slot],allocated_b[slot]} <= {s_descriptors,s_bytes};
                    {progress_d[slot],progress_b[slot]} <= '0;
                end else if (refund && return_slot==INDEX) begin
                    {progress_d[slot],progress_b[slot]} <= {next_d,next_b};
                    active_slots[slot] <= !retire;
                    if (retire)
                        published[slot] <= 0;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {pending_grant,pending_ack,used_port_descriptors,used_port_bytes} <= '0;
            {g_status,g_slot,g_lane,g_run,g_generation,g_descriptors,g_bytes,g_tag,g_payload,g_blocked} <= '0;
            {a_status,a_slot,a_run,a_generation,a_tag,a_released_descriptors,a_released_bytes,a_closed} <= '0;
        end else begin
            used_port_descriptors <= port_after_d+(book ? s_descriptors : DESC_W'(0));
            used_port_bytes <= port_after_b+(book ? s_bytes : BYTE_W'(0));
            if (s_ready)
                pending_grant <= s_valid;
            if (r_ready)
                pending_ack <= r_valid;
            if (take_request) begin
                {g_status,g_slot,g_lane,g_run,g_descriptors,g_bytes,g_tag,g_payload} <=
                    {booking_status,s_slot,s_lane,s_run,s_descriptors,s_bytes,s_tag,s_payload};
                g_generation <= book ? next_generation : '0;
                g_blocked <= booking_status==NO_CREDIT ? scope_block : '0;
            end
            if (take_return) begin
                {a_status,a_slot,a_run,a_generation,a_tag} <= {return_status,r_slot,r_run,r_generation,r_tag};
                {a_released_descriptors,a_released_bytes,a_closed} <= {release_d,release_b,retire};
            end
        end
    end

`ifdef FORMAL_VECTOR
    localparam integer TOTAL_D_W = DESC_W+$clog2(SLOTS+1);
    localparam integer TOTAL_B_W = BYTE_W+$clog2(SLOTS+1);
    logic [TOTAL_D_W-1:0] conserved_d;
    logic [TOTAL_B_W-1:0] conserved_b;
    always @* begin
        conserved_d = '0;
        conserved_b = '0;
        for (integer slot=0;slot<SLOTS;slot=slot+1)
            if (active_slots[slot]) begin
                conserved_d = conserved_d+TOTAL_D_W'(allocated_d[slot])-TOTAL_D_W'(progress_d[slot]);
                conserved_b = conserved_b+TOTAL_B_W'(allocated_b[slot])-TOTAL_B_W'(progress_b[slot]);
            end
    end
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(g_valid && !g_ready))
                assert(g_valid && $stable({g_status,g_slot,g_lane,g_run,g_generation,
                    g_descriptors,g_bytes,g_tag,g_payload,g_blocked}));
            if ($past(a_valid && !a_ready))
                assert(a_valid && $stable({a_status,a_slot,a_run,a_generation,a_tag,
                    a_released_descriptors,a_released_bytes,a_closed}));
            assert(used_port_descriptors<=PORT_DESCRIPTORS && used_port_bytes<=PORT_BYTES);
            assert(TOTAL_D_W'(used_port_descriptors)==conserved_d &&
                   TOTAL_B_W'(used_port_bytes)==conserved_b);
            for (integer lane=0;lane<LANES;lane=lane+1) begin
                assert(lane_d[lane]<=LANE_DESCRIPTORS[lane*DESC_W+:DESC_W]);
                assert(lane_b[lane]<=LANE_BYTES[lane*BYTE_W+:BYTE_W]);
            end
            cover(book && retire && request_slot==return_slot);
            cover(a_valid && a_status==NO_CHANGE);
`ifndef FORMAL_SELECT
            cover(g_valid && g_status==NO_CREDIT && g_blocked==4'b1111);
`endif
        end
    end
`endif
endmodule

/* verilator lint_on DECLFILENAME */

`default_nettype wire
