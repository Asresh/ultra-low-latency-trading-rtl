`timescale 1ns/1ps
`default_nettype none

// Compare declared message bytes with byte zero in the least significant lane.
// The reduction tree reports the first differing byte or missing-byte boundary.
module mold_byte_difference #(
    parameter integer BYTES = 64,
    localparam integer OFFSET_W = $clog2(BYTES+1)
) (
    input wire [15:0] a_length, b_length,
    input wire [8*BYTES-1:0] a_body, b_body,
    output wire different,
    output wire [OFFSET_W-1:0] offset,
    output wire [7:0] a_byte, b_byte
);
    localparam integer LEAVES = 1 << $clog2(BYTES);
    wire [2*LEAVES-1:1] mismatch;
    wire [OFFSET_W-1:0] first [1:2*LEAVES-1];
    wire [7:0] a_values [1:2*LEAVES-1], b_values [1:2*LEAVES-1];

    for (genvar leaf=0; leaf<LEAVES; leaf++) begin : lanes
        if (leaf<BYTES) begin : body
            wire a_present = a_length > 16'(leaf);
            wire b_present = b_length > 16'(leaf);
            assign a_values[LEAVES+leaf] = a_present ? a_body[8*leaf+:8] : '0;
            assign b_values[LEAVES+leaf] = b_present ? b_body[8*leaf+:8] : '0;
            assign mismatch[LEAVES+leaf] = (a_present != b_present) ||
                  (a_present && b_present && a_body[8*leaf+:8] != b_body[8*leaf+:8]);
        end else begin : pad
            assign mismatch[LEAVES+leaf] = 0;
            assign a_values[LEAVES+leaf] = '0;
            assign b_values[LEAVES+leaf] = '0;
        end
        assign first[LEAVES+leaf] = OFFSET_W'(leaf);
    end

    for (genvar branch=1; branch<LEAVES; branch++) begin : tree
        assign mismatch[branch] = mismatch[2*branch] || mismatch[2*branch+1];
        assign first[branch] = mismatch[2*branch] ? first[2*branch] : first[2*branch+1];
        assign a_values[branch] = mismatch[2*branch] ? a_values[2*branch] : a_values[2*branch+1];
        assign b_values[branch] = mismatch[2*branch] ? b_values[2*branch] : b_values[2*branch+1];
    end

    assign different = mismatch[1];
    assign offset = different ? first[1] : '0;
    assign a_byte = different ? a_values[1] : '0;
    assign b_byte = different ? b_values[1] : '0;

`ifdef FORMAL_COPY_INTEGRITY
    always @* begin
        if (a_length <= 16'(BYTES) && b_length <= 16'(BYTES)) begin
            if (!different)
                assert(a_length == b_length);
            for (integer i=0; i<BYTES; i=i+1) begin
                if (!different || OFFSET_W'(i) < offset) begin
                    assert((a_length > 16'(i)) == (b_length > 16'(i)));
                    if (a_length > 16'(i))
                        assert(a_body[8*i+:8] == b_body[8*i+:8]);
                end
            end
            if (different) begin
                assert(offset < OFFSET_W'(BYTES));
                assert(a_byte != b_byte || ((a_length > 16'(offset)) != (b_length > 16'(offset))));
            end
        end
    end
`endif
endmodule

`default_nettype wire
