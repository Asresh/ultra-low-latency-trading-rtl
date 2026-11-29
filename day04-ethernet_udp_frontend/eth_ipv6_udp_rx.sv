`timescale 1ns/1ps
`default_nettype none
`include "frontend_codes.svh"

module eth_ipv6_udp_rx #(
    parameter integer MAX_FRAME = 1536,
    parameter integer MAX_EXT_BYTES = 128
) (
    input wire clk,
    input wire rst,
    input wire [63:0] timestamp,
    input wire mac_valid,
    output wire mac_ready,
    input wire [74:0] mac_beat,
    output wire info_valid,
    input wire info_ready,
    output wire [639:0] info_data,
    output wire payload_valid,
    input wire payload_ready,
    output wire [63:0] payload_data,
    output wire [7:0] payload_keep,
    output wire payload_first,
    output wire payload_last
);
    logic capture_bank, retire_bank, replaying;
    wire [1:0] bank_capture_valid, bank_capture_ready, bank_info_valid, bank_info_ready;
    wire [1:0] bank_payload_valid, bank_payload_ready, bank_payload_first, bank_payload_last;
    wire [1:0][639:0] bank_info;
    wire [1:0][63:0] bank_payload;
    wire [1:0][7:0] bank_keep;
    wire capture_end = mac_valid && mac_ready && mac_beat[72];
    wire info_transfer = info_valid && info_ready;
    wire payload_transfer_end = payload_valid && payload_ready && payload_last;
    wire has_payload = info_data[639:632] == `FE_OK && info_data[127:112] != 0;

    assign mac_ready = bank_capture_ready[capture_bank];
    assign info_valid = !rst && !replaying && bank_info_valid[retire_bank];
    assign info_data = bank_info[retire_bank];
    assign payload_valid = !rst && replaying && bank_payload_valid[retire_bank];
    assign payload_data = bank_payload[retire_bank];
    assign payload_keep = bank_keep[retire_bank];
    assign payload_first = bank_payload_first[retire_bank];
    assign payload_last = bank_payload_last[retire_bank];

    for (genvar i = 0; i < 2; i++) begin : bank
        localparam logic KEY = 1'(i);
        assign bank_capture_valid[i] = mac_valid && capture_bank == KEY;
        assign bank_info_ready[i] = info_transfer && retire_bank == KEY;
        assign bank_payload_ready[i] = replaying && payload_ready && retire_bank == KEY;
        eth_ipv6_rx_bank #(.MAX_FRAME(MAX_FRAME),.MAX_EXT_BYTES(MAX_EXT_BYTES)) receiver (
            .clk,.rst,.timestamp,
            .mac_valid(bank_capture_valid[i]),.mac_ready(bank_capture_ready[i]),.mac_beat,
            .info_valid(bank_info_valid[i]),.info_ready(bank_info_ready[i]),.info_data(bank_info[i]),
            .payload_valid(bank_payload_valid[i]),.payload_ready(bank_payload_ready[i]),
            .payload_data(bank_payload[i]),.payload_keep(bank_keep[i]),
            .payload_first(bank_payload_first[i]),.payload_last(bank_payload_last[i])
        );
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {capture_bank,retire_bank,replaying} <= '0;
        end else begin
            if (capture_end)
                capture_bank <= !capture_bank;
            if (info_transfer && has_payload)
                replaying <= 1;
            if (payload_transfer_end || (info_transfer && !has_payload)) begin
                replaying <= 0;
                retire_bank <= !retire_bank;
            end
        end
    end
`ifdef FORMAL_IPV6_RX
    logic started = 0;
    logic [1:0] awaiting_retirement;
    wire retires = payload_transfer_end || (info_transfer && !has_payload);
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume (rst);
        if (rst)
            awaiting_retirement <= 0;
        else if (capture_end != retires)
            awaiting_retirement <= capture_end ? awaiting_retirement+1'b1 : awaiting_retirement-1'b1;

        if (rst)
            assert (!mac_ready && !info_valid && !payload_valid);
        if (started && !rst && $past(!rst)) begin
            assert ($onehot0(bank_capture_valid) && $onehot0(bank_info_ready) && $onehot0(bank_payload_ready));
            assert (awaiting_retirement <= 2);
            assert ((capture_bank != retire_bank) == (awaiting_retirement == 1));
            if (awaiting_retirement == 2)
                assert (!mac_ready);
            if (info_valid || payload_valid)
                assert (awaiting_retirement != 0);
            assert (!(info_valid && payload_valid));
            if (payload_valid)
                assert (replaying && payload_keep != 0 && info_data[639:632] == `FE_OK);
            if ($past(info_valid && !info_ready))
                assert (info_valid && $stable(info_data));
            if ($past(payload_valid && !payload_ready))
                assert (payload_valid && $stable({payload_data,payload_keep,payload_first,payload_last}));
            if ($past(info_transfer && !has_payload))
                assert (!payload_valid);
            if ($past(payload_transfer_end))
                assert (!payload_valid);
        end
    end
`endif
endmodule

`default_nettype wire
