`timescale 1ns/1ps
`default_nettype none

// A checkpoint may close admission while a previously accepted command is
// still waiting. Retain that command until the local consumer accepts it.
module risk_checkpoint_gate #(
    parameter integer WIDTH = 1
) (
    input wire clk, rst,
    input wire admit,
    input wire s_valid,
    output wire s_ready,
    input wire [WIDTH-1:0] s_data,
    output wire m_valid,
    input wire m_ready,
    output logic [WIDTH-1:0] m_data,
    output wire empty
);
    logic held;
    wire send = m_valid && m_ready;
    wire take = s_valid && s_ready;

    assign empty = !held;
    assign m_valid = !rst && held;
    assign s_ready = !rst && admit && (!held || send);

    always_ff @(posedge clk) begin
        if (rst) begin
            held <= 0;
            m_data <= 0;
        end else begin
            if (take) begin
                held <= 1;
                m_data <= s_data;
            end else if (send) begin
                held <= 0;
            end
        end
    end
endmodule

`default_nettype wire
