`timescale 1ns/1ps
`default_nettype none

// Attach native banked configuration and committed CQ observations to the broker.
module dma_banked_cq_notify #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer AGE_W = 16,
    parameter integer EPOCH_W = 16,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1,
    localparam integer COUNT_W = RING_LOG+1
) (
    input wire clk,
    input wire reset,
    input wire [BANKS-1:0] native_enabled,
    input wire [BANKS-1:0][31:0] native_head,
    input wire [BANKS-1:0][31:0] native_tail,
    input wire native_cfg_valid,
    input wire native_cfg_ready,
    input wire [BANK_W-1:0] native_cfg_bank,
    input wire native_cfg_ack,
    input wire native_cfg_ok,
    output wire [BANKS-1:0] configuring,

    input wire note_cfg_valid,
    output wire note_cfg_ready,
    input wire [BANK_W-1:0] note_cfg_bank,
    input wire [1:0] note_cfg_mode,
    input wire [COUNT_W-1:0] note_cfg_min,
    input wire [COUNT_W-1:0] note_cfg_max,
    input wire [AGE_W-1:0] note_cfg_delay,
    input wire [15:0] note_cfg_vector,
    output wire note_cfg_error,

    output wire note_valid,
    input wire note_ready,
    output wire [BANK_W-1:0] note_bank,
    output wire [EPOCH_W-1:0] note_epoch,
    output wire [15:0] note_vector,
    output wire [2:0] note_reason,
    output wire [31:0] note_head,
    output wire [31:0] note_first,
    output wire [31:0] note_tail,
    output wire [COUNT_W-1:0] note_count,
    output wire [COUNT_W-1:0] note_unreturned,
    output wire [AGE_W-1:0] note_age,
    output wire [COUNT_W-1:0] note_threshold,
    output wire [BANKS-1:0][EPOCH_W-1:0] current_epoch,
    output wire [BANKS-1:0] epoch_exhausted,
    output wire [BANKS-1:0] cursor_fault
);

    logic pending;
    logic [BANK_W-1:0] tracked_bank;
    wire accepted = !reset && native_cfg_valid && native_cfg_ready;
    wire [BANKS-1:0] epoch_step;

    always_ff @(posedge clk) begin
        if (reset) begin
            {pending,tracked_bank} <= '0;
        end else if (accepted) begin
            pending <= 1;
            tracked_bank <= native_cfg_bank;
        end else if (native_cfg_ack) begin
            pending <= 0;
        end
    end

    for (genvar bank = 0; bank < BANKS; bank++) begin : tap
        localparam logic [BANK_W-1:0] KEY = BANK_W'(bank);
        assign configuring[bank] = !reset &&
            ((pending && tracked_bank == KEY) || (accepted && native_cfg_bank == KEY));
        assign epoch_step[bank] = !reset && pending && tracked_bank == KEY && native_cfg_ack && native_cfg_ok;
    end

    dma_cq_notifications #(.BANKS(BANKS),.RING_LOG(RING_LOG),.AGE_W(AGE_W),.EPOCH_W(EPOCH_W)) broker (.*);
endmodule

`default_nettype wire
