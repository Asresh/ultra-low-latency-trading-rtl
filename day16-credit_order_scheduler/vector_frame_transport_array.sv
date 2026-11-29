`timescale 1ns/1ps
`default_nettype none

// Bank private capture and transmit by physical path. Only the credit
// request and its acknowledgement use a shared round-robin channel.
module vector_frame_transport_array #(
    parameter integer PATHS=2,
    parameter integer SLOT_W=4,
    parameter integer RUN_W=12,
    parameter integer GEN_W=12,
    parameter integer EPOCH_W=8,
    parameter integer DESC_W=6,
    parameter integer BYTE_W=12,
    parameter integer POINTER_W=64,
    parameter integer BUS_BYTES=8,
    parameter integer MAX_BYTES=128,
    parameter integer IDLE_LIMIT=64,
    localparam integer PATH_W=$clog2(PATHS+1),
    localparam integer DATA_W=8*BUS_BYTES
) (
    input wire clk,rst,
    input wire [PATHS-1:0] s_valid,
    output wire [PATHS-1:0] s_ready,
    input wire [PATHS*SLOT_W-1:0] s_slots,
    input wire [PATHS*RUN_W-1:0] s_runs,
    input wire [PATHS*GEN_W-1:0] s_generations,
    input wire [PATHS*EPOCH_W-1:0] s_epochs,
    input wire [PATHS*DESC_W-1:0] s_descriptors,
    input wire [PATHS*BYTE_W-1:0] s_bytes,
    input wire [PATHS*16-1:0] s_tags,
    input wire [PATHS*POINTER_W-1:0] s_pointers,

    output wire [PATHS-1:0] q_valid,
    input wire [PATHS-1:0] q_ready,
    output wire [PATHS*SLOT_W-1:0] q_slots,
    output wire [PATHS*RUN_W-1:0] q_runs,
    output wire [PATHS*GEN_W-1:0] q_generations,
    output wire [PATHS*EPOCH_W-1:0] q_epochs,
    output wire [PATHS*BYTE_W-1:0] q_bytes,
    output wire [PATHS*POINTER_W-1:0] q_pointers,

    input wire [PATHS-1:0] b_valid,
    output wire [PATHS-1:0] b_ready,
    input wire [PATHS*SLOT_W-1:0] b_slots,
    input wire [PATHS*RUN_W-1:0] b_runs,
    input wire [PATHS*GEN_W-1:0] b_generations,
    input wire [PATHS*EPOCH_W-1:0] b_epochs,
    input wire [PATHS*DATA_W-1:0] b_data,
    input wire [PATHS*BUS_BYTES-1:0] b_keep,
    input wire [PATHS-1:0] b_last,b_failed,

    output wire [PATHS-1:0] m_valid,
    input wire [PATHS-1:0] m_ready,
    output wire [PATHS*DATA_W-1:0] m_data,
    output wire [PATHS*BUS_BYTES-1:0] m_keep,
    output wire [PATHS-1:0] m_last,
    output wire [PATHS*16-1:0] m_tags,

    output wire r_valid,
    input wire r_ready,
    output wire [PATH_W-1:0] r_path,
    output wire [SLOT_W-1:0] r_slot,
    output wire [RUN_W-1:0] r_run,
    output wire [GEN_W-1:0] r_generation,
    output wire [EPOCH_W-1:0] r_epoch,
    output wire [1:0] r_mask,
    output wire [DESC_W-1:0] r_descriptor_total,
    output wire [BYTE_W-1:0] r_byte_total,
    output wire [15:0] r_tag,

    input wire a_valid,
    output wire a_ready,
    input wire [PATH_W-1:0] a_path,
    input wire [SLOT_W-1:0] a_slot,
    input wire [RUN_W-1:0] a_run,
    input wire [GEN_W-1:0] a_generation,
    input wire [EPOCH_W-1:0] a_epoch,
    input wire [2:0] a_status,
    input wire [DESC_W-1:0] a_released_descriptors,
    input wire [BYTE_W-1:0] a_released_bytes,
    input wire [15:0] a_tag,
    input wire a_closed,

    output wire [PATHS-1:0] log_valid,
    input wire [PATHS-1:0] log_ready,
    output wire [PATHS*16-1:0] log_tags,
    output wire [PATHS*4-1:0] log_results,
    output wire [PATHS*BYTE_W-1:0] log_captured,log_sent,
    output wire [PATHS*32-1:0] unsolicited_beats,
    output wire [PATHS-1:0] fenced
);
    localparam integer LEASE_W=SLOT_W+RUN_W+GEN_W+EPOCH_W+16;
    localparam integer REQUEST_W=LEASE_W+2+DESC_W+BYTE_W;
    localparam integer REPLY_W=LEASE_W+3+DESC_W+BYTE_W+1;
    wire [PATHS-1:0] return_valid,return_ready,reply_valid,reply_ready;
    wire [PATHS*REQUEST_W-1:0] requests;
    wire [REQUEST_W-1:0] selected_request;
    wire [REPLY_W-1:0] selected_reply;
    wire wrong_path;
    assign {r_slot,r_run,r_generation,r_epoch,r_mask,r_descriptor_total,r_byte_total,r_tag}=selected_request;

    wire [SLOT_W-1:0] reply_slot;
    wire [RUN_W-1:0] reply_run;
    wire [GEN_W-1:0] reply_generation;
    wire [EPOCH_W-1:0] reply_epoch;
    wire [2:0] reply_status;
    wire [DESC_W-1:0] reply_descriptors;
    wire [BYTE_W-1:0] reply_bytes;
    wire [15:0] reply_tag;
    wire reply_closed;
    assign {reply_slot,reply_run,reply_generation,reply_epoch,reply_status,
            reply_descriptors,reply_bytes,reply_tag,reply_closed}=selected_reply;

    vector_frame_return_mux #(.PATHS(PATHS),.REQUEST_W(REQUEST_W),.REPLY_W(REPLY_W)) return_bus (
        .clk,.rst,.s_valid(return_valid),.s_ready(return_ready),.s_requests(requests),
        .r_valid,.r_ready,.r_path,.r_request(selected_request),.a_valid,.a_ready,.a_path,
        .a_reply({a_slot,a_run,a_generation,a_epoch,a_status,a_released_descriptors,a_released_bytes,a_tag,a_closed}),
        .m_valid(reply_valid),.m_ready(reply_ready),.m_reply(selected_reply),.m_address_fault(wrong_path)
    );

    for (genvar path=0;path<PATHS;path=path+1) begin : g_adapter
        wire [SLOT_W-1:0] slot;
        wire [RUN_W-1:0] run;
        wire [GEN_W-1:0] generation;
        wire [EPOCH_W-1:0] epoch;
        wire [1:0] mask;
        wire [DESC_W-1:0] descriptors;
        wire [BYTE_W-1:0] bytes;
        wire [15:0] tag;
        assign requests[path*REQUEST_W+:REQUEST_W]={slot,run,generation,epoch,mask,descriptors,bytes,tag};

        vector_frame_adapter #(.SLOT_W(SLOT_W),.RUN_W(RUN_W),.GEN_W(GEN_W),.EPOCH_W(EPOCH_W),
            .DESC_W(DESC_W),.BYTE_W(BYTE_W),.POINTER_W(POINTER_W),.BUS_BYTES(BUS_BYTES),
            .MAX_BYTES(MAX_BYTES),.IDLE_LIMIT(IDLE_LIMIT)) frame (
            .clk,.rst,.s_valid(s_valid[path]),.s_ready(s_ready[path]),
            .s_slot(s_slots[path*SLOT_W+:SLOT_W]),.s_run(s_runs[path*RUN_W+:RUN_W]),
            .s_generation(s_generations[path*GEN_W+:GEN_W]),.s_epoch(s_epochs[path*EPOCH_W+:EPOCH_W]),
            .s_descriptors(s_descriptors[path*DESC_W+:DESC_W]),.s_bytes(s_bytes[path*BYTE_W+:BYTE_W]),
            .s_tag(s_tags[path*16+:16]),.s_pointer(s_pointers[path*POINTER_W+:POINTER_W]),
            .q_valid(q_valid[path]),.q_ready(q_ready[path]),
            .q_slot(q_slots[path*SLOT_W+:SLOT_W]),.q_run(q_runs[path*RUN_W+:RUN_W]),
            .q_generation(q_generations[path*GEN_W+:GEN_W]),.q_epoch(q_epochs[path*EPOCH_W+:EPOCH_W]),
            .q_bytes(q_bytes[path*BYTE_W+:BYTE_W]),.q_pointer(q_pointers[path*POINTER_W+:POINTER_W]),
            .b_valid(b_valid[path]),.b_ready(b_ready[path]),
            .b_slot(b_slots[path*SLOT_W+:SLOT_W]),.b_run(b_runs[path*RUN_W+:RUN_W]),
            .b_generation(b_generations[path*GEN_W+:GEN_W]),.b_epoch(b_epochs[path*EPOCH_W+:EPOCH_W]),
            .b_data(b_data[path*DATA_W+:DATA_W]),.b_keep(b_keep[path*BUS_BYTES+:BUS_BYTES]),
            .b_last(b_last[path]),.b_failed(b_failed[path]),
            .m_valid(m_valid[path]),.m_ready(m_ready[path]),.m_data(m_data[path*DATA_W+:DATA_W]),
            .m_keep(m_keep[path*BUS_BYTES+:BUS_BYTES]),.m_last(m_last[path]),.m_tag(m_tags[path*16+:16]),
            .r_valid(return_valid[path]),.r_ready(return_ready[path]),.r_slot(slot),.r_run(run),
            .r_generation(generation),.r_epoch(epoch),.r_mask(mask),
            .r_descriptor_total(descriptors),.r_byte_total(bytes),.r_tag(tag),
            .a_valid(reply_valid[path]),.a_ready(reply_ready[path]),.a_slot(reply_slot),.a_run(reply_run),
            .a_generation(reply_generation),.a_epoch(reply_epoch),.a_status(wrong_path ? 3'd7 : reply_status),
            .a_released_descriptors(reply_descriptors),.a_released_bytes(reply_bytes),.a_tag(reply_tag),
            .a_closed(reply_closed),
            .log_valid(log_valid[path]),.log_ready(log_ready[path]),.log_tag(log_tags[path*16+:16]),
            .log_result(log_results[path*4+:4]),.log_captured(log_captured[path*BYTE_W+:BYTE_W]),
            .log_sent(log_sent[path*BYTE_W+:BYTE_W]),.unsolicited_beats(unsolicited_beats[path*32+:32]),
            .fenced(fenced[path])
        );
    end
endmodule

`default_nettype wire
