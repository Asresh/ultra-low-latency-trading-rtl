`timescale 1ns/1ps
`default_nettype none

// One reflected IEEE CRC-32 record with zero-padded little-endian bytes.
module market_handover_crc #(
    parameter integer DATA_W=32,
    localparam integer BYTES=(DATA_W+7)/8
) (
    input wire [31:0] previous,
    input wire [DATA_W-1:0] record,
    output logic [31:0] next_crc
);
    wire [8*BYTES-1:0] bytes=(8*BYTES)'(record);
    always @* begin
        next_crc=previous;
        for (integer lane=0;lane<BYTES;lane++) begin
            next_crc=next_crc^{24'd0,bytes[8*lane+:8]};
            for (integer bit_index=0;bit_index<8;bit_index++)
                next_crc=(next_crc>>1)^(next_crc[0] ? 32'hedb88320 : 32'd0);
        end
    end
endmodule

`default_nettype wire
