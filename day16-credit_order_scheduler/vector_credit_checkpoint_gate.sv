`timescale 1ns/1ps
`default_nettype none

// Bind the checkpoint inspector to the native lease table and credit pins.
module vector_credit_checkpoint_gate #(
    parameter integer ID_W=16,DRAIN_MAX=32,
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
    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W,
    localparam integer SUM_D_W=DESC_W+SLOT_W,SUM_B_W=BYTE_W+SLOT_W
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
    input wire cp_valid,
    output wire cp_ready,
    input wire [ID_W-1:0] cp_id,
    output wire checkpoint_paused,
    output wire image_valid,
    input wire image_ready,
    output wire [ID_W-1:0] image_id,
    output wire [SLOT_W-1:0] image_slot,
    output wire [ROW_W-1:0] image_row,
    output wire image_last,
    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output wire [2:0] done_status,
    output wire [SLOTS-1:0] done_live,done_bad_rows,
    output wire [LANES-1:0] done_bad_lanes,
    output wire [1:0] done_bad_port,
    output wire [DESC_W-1:0] done_native_d,
    output wire [BYTE_W-1:0] done_native_b,
    output wire [SUM_D_W-1:0] done_sum_d,
    output wire [SUM_B_W-1:0] done_sum_b,
    output wire [31:0] done_crc32
);


    wire book_ready,return_ready;
    wire ledger_drained=!g_valid && !a_valid;
    wire [SLOT_W-1:0] inspect_slot;
    wire [ROW_W-1:0] inspect_row;
    assign s_ready=book_ready && !checkpoint_paused;
    assign r_ready=return_ready && !checkpoint_paused;

    vector_credit_ledger_core #(
        .LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),.GEN_W(GEN_W),.RUN_W(RUN_W),
        .DATA_W(DATA_W),.PORT_DESCRIPTORS(PORT_DESCRIPTORS),.PORT_BYTES(PORT_BYTES),
        .LANE_DESCRIPTORS(LANE_DESCRIPTORS),.LANE_BYTES(LANE_BYTES)
    ) ledger (
        .s_valid(s_valid && !checkpoint_paused),.s_ready(book_ready),
        .r_valid(r_valid && !checkpoint_paused),.r_ready(return_ready),.*
    );

    vector_credit_checkpoint #(
        .LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),.GEN_W(GEN_W),.RUN_W(RUN_W),
        .ID_W(ID_W),.DRAIN_MAX(DRAIN_MAX)
    ) checkpoint (.*);

`ifdef FORMAL_NATIVE_CHECKPOINT
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(!checkpoint_paused || (!s_ready && !r_ready));
            if(checkpoint_paused && ledger_drained && $past(checkpoint_paused && ledger_drained))
                assert($stable({used_port_descriptors,used_port_bytes,used_lane_descriptors,used_lane_bytes,active_slots}));
            if(done_valid) begin
                assert(done_status<=2);
                if(done_status==0)
                    assert(done_bad_rows=='0 && done_bad_lanes=='0 && done_bad_port=='0);
            end
            cover(done_valid && done_status==0 && done_live!=0);
            cover(image_valid && !image_ready && ((s_valid && s_ready) || (r_valid && r_ready)));
            cover(checkpoint_paused && g_valid && g_ready);
        end
    end
`endif
endmodule

`default_nettype wire
