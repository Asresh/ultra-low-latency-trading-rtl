`timescale 1ns/1ps
`default_nettype none

// One quotient digit per clock. Callers supply a positive divisor.
module cash_variable_divider #(
    parameter integer NUM_W = 81,
    parameter integer DEN_W = 20,
    localparam integer DIGIT_W = $clog2(NUM_W+1)
) (
    input wire clk,
    input wire rst,
    input wire s_valid,
    output wire s_ready,
    input wire [NUM_W-1:0] s_number,
    input wire [DEN_W-1:0] s_divisor,
    output wire m_valid,
    input wire m_ready,
    output logic [NUM_W-1:0] m_whole,
    output logic [DEN_W-1:0] m_remainder
);
    logic [NUM_W-1:0] shifts;
    logic [DEN_W-1:0] divisor;
    logic [DIGIT_W-1:0] remaining;
    logic pending;
    wire [DEN_W:0] trial = {m_remainder,shifts[NUM_W-1]};
    wire subtract = trial >= {1'b0,divisor};

    assign s_ready = !rst && remaining==0 && (!pending || m_ready);
    assign m_valid = !rst && pending;

    always_ff @(posedge clk) begin
        if (rst) begin
            {shifts,divisor,remaining,pending,m_whole,m_remainder} <= '0;
        end else begin
            if (m_ready)
                pending <= 0;
            if (s_valid && s_ready) begin
                shifts <= s_number;
                divisor <= s_divisor;
                remaining <= DIGIT_W'(NUM_W);
                {m_whole,m_remainder} <= '0;
            end else if (remaining!=0) begin
                shifts <= shifts << 1;
                m_whole <= (m_whole << 1) | NUM_W'(subtract);
                m_remainder <= DEN_W'(trial-(subtract ? {1'b0,divisor} : '0));
                remaining <= remaining-1'b1;
                if (remaining==1)
                    pending <= 1;
            end
        end
    end
endmodule

`default_nettype wire
