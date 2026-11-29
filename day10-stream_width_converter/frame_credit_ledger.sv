`timescale 1ns/1ps
`default_nettype none

// In-order source reservation. A physically busy slot returns only after its
// full frame was published and the destination sent its final-transfer credit.
module frame_credit_ledger #(
    parameter integer SLOT_W=2,
    localparam integer SLOTS=1 << SLOT_W
) (
    input wire clk,
    input wire reset,
    input wire capture_fire,
    input wire capture_last,
    output wire can_capture,
    output logic [SLOT_W-1:0] write_slot,
    output logic filling,
    output logic [SLOTS-1:0] free_slots,
    input wire return_valid,
    input wire [SLOT_W-1:0] return_slot,
    output wire bad_return
);
    wire reserved_by_writer=filling && return_slot==write_slot;
    assign can_capture=!reset && (filling || free_slots[write_slot]);
    assign bad_return=!reset && return_valid && (free_slots[return_slot] || reserved_by_writer);
    wire credit=!reset && return_valid && !bad_return;
    wire reserve=capture_fire && can_capture && !filling;

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            free_slots<='1;
            {write_slot,filling}<='0;
        end else begin
            if (credit)
                free_slots[return_slot]<=1;
            if (reserve)
                free_slots[write_slot]<=0;
            if (capture_fire && can_capture) begin
                filling<=!capture_last;
                if (capture_last)
                    write_slot<=write_slot+1'b1;
            end
        end
    end

`ifdef FORMAL_FRAME_CREDITS
    logic began=0;
    always @(posedge clk) begin
        began<=1;
        if (!began)
            assume (reset);
        if (began && !reset && $past(!reset)) begin
            if (filling)
                assert (!free_slots[write_slot]);
            if ($past(reserve))
                assert (!free_slots[$past(write_slot)]);
            if ($past(credit))
                assert (free_slots[$past(return_slot)]);
            if ($past(capture_fire && can_capture && capture_last))
                assert (write_slot==$past(write_slot)+1'b1 && !filling);
            else
                assert ($stable(write_slot));
            if ($past(bad_return && !reserve))
                assert ($stable(free_slots));
        end
    end
`endif
endmodule

`default_nettype wire
