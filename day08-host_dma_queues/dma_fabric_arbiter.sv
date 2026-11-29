`timescale 1ns/1ps
`default_nettype none

// Own a lane from its first visible offer through a transaction's last beat.
module dma_fabric_arbiter #(
    parameter integer BANKS = 2,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1
) (
    input  wire clk,
    input  wire reset,
    input  wire [BANKS-1:0] request,
    input  wire finish,
    output wire valid,
    output wire [BANK_W-1:0] bank
);
    logic [BANK_W-1:0] next_bank, owner, candidate;
    logic held, found;
    always_comb begin
        integer trial;
        found = 0;
        candidate = next_bank;
        for (integer offset = 0; offset < BANKS; offset++) begin
            trial = int'(next_bank) + offset;
            if (trial >= BANKS)
                trial = trial - BANKS;
            if (!found && request[trial]) begin
                candidate = BANK_W'(trial);
                found = 1;
            end
        end
    end

    assign valid = !reset && (held || found);
    assign bank = held ? owner : candidate;

    always_ff @(posedge clk) begin
        if (reset) begin
            {next_bank,owner,held} <= '0;
        end else if (finish) begin
            next_bank <= bank == BANK_W'(BANKS-1) ? '0 : bank + 1'b1;
            held <= 0;
        end else if (!held && found) begin
            owner <= candidate;
            held <= 1;
        end
    end

`ifdef FORMAL_BANKED_DMA
    logic formal_started = 0;
    always @(posedge clk) begin
        formal_started <= 1;
        if (formal_started && !reset && $past(!reset) && $past(valid && !finish))
            assert(valid && bank == $past(bank));
    end
`endif
endmodule

`default_nettype wire
