`timescale 1ns/1ps
`default_nettype none

module tb_quote_self_match_guard #(
    parameter integer SLOTS=4,
    parameter integer GEN_W=3,
    localparam integer SLOT_W=$clog2(SLOTS+1),
    localparam integer INPUT_W=SLOT_W+45,
    localparam integer EVID_W=SLOT_W+GEN_W+2,
    localparam integer GRANT_W=INPUT_W+SLOT_W+2*GEN_W+17,
    localparam integer ACK_W=EVID_W+7
);
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic s_valid=0,e_valid=0,m_ready=0,a_ready=0;
    logic [INPUT_W-1:0] command=0;
    logic [EVID_W-1:0] evidence=0;
    wire s_ready,e_ready,m_valid,a_valid;
    wire [SLOT_W-1:0] s_slot,m_slot,m_blocker,e_slot,a_slot;
    wire [1:0] s_instrument,m_instrument,s_venue,m_venue,e_op,a_status,a_op,a_before,a_after;
    wire [3:0] s_group,m_group;
    wire s_ask,m_ask,m_blocker_confirmed;
    wire [11:0] s_price,m_price,m_blocker_price;
    wire [7:0] s_quantity,m_quantity;
    wire [15:0] s_tag,m_tag;
    wire [GEN_W-1:0] m_generation,m_blocker_generation,e_generation,a_generation;
    wire [2:0] m_status;
    wire [SLOTS-1:0] active_slots,confirmed_slots;
    assign {s_slot,s_instrument,s_venue,s_group,s_ask,s_price,s_quantity,s_tag}=command;
    assign {e_op,e_slot,e_generation}=evidence;
    quote_self_match_guard #(.SLOTS(SLOTS),.GEN_W(GEN_W),.GROUP_W(4),.PRICE_W(12),.QTY_W(8)) dut (.*);

    wire [GRANT_W-1:0] gr={m_valid,m_status,m_slot,m_instrument,m_venue,m_group,m_ask,m_price,
                         m_quantity,m_tag,m_generation,m_blocker,m_blocker_generation,m_blocker_price,m_blocker_confirmed};
    wire [ACK_W-1:0] er={a_valid,a_status,a_op,a_slot,a_generation,a_before,a_after};
    logic [GRANT_W-1:0] grant_held;
    logic [ACK_W-1:0] proof_held;
    logic grant_stall=0,proof_stall=0;

    initial begin
        string vectors,wave;
        integer file,fields,edges,grants,proofs;
        logic expected_sr,expected_er;
        logic [GRANT_W-1:0] expected_grant;
        logic [ACK_W-1:0] expected_proof;
        logic [SLOTS-1:0] expected_active,expected_live;
        if(!$value$plusargs("vectors=%s",vectors)) $fatal(1,"missing self-match vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_quote_self_match_guard);
        end
        file=$fopen(vectors,"r");
        if(file==0) $fatal(1,"could not open self-match vectors");
        {edges,grants,proofs}='0;
        @(negedge clk);
        fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h %h %h",rst,s_valid,command,
                  e_valid,evidence,m_ready,a_ready,expected_sr,expected_er,expected_grant,expected_proof,
                  expected_active,expected_live);
        while(fields==13) begin
            @(posedge clk);
            if(s_ready!==expected_sr || e_ready!==expected_er ||
               m_valid!==expected_grant[GRANT_W-1] || (m_valid && gr!==expected_grant) ||
               a_valid!==expected_proof[ACK_W-1] || (a_valid && er!==expected_proof) ||
               (!rst && {active_slots,confirmed_slots}!=={expected_active,expected_live}))
                $fatal(1,"self-match mismatch at %0d: grant %h/%h evidence %h/%h active %b/%b",
                       edges,gr,expected_grant,er,expected_proof,active_slots,expected_active);
            if(!rst && ((grant_stall && (!m_valid || gr!==grant_held)) ||
                       (proof_stall && (!a_valid || er!==proof_held))))
                $fatal(1,"stalled self-match response changed");
            grant_stall=m_valid && !m_ready;
            proof_stall=a_valid && !a_ready;
            grant_held=gr;
            proof_held=er;
            edges++;
            grants+=int'(m_valid && m_ready);
            proofs+=int'(a_valid && a_ready);
            @(negedge clk);
            fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h %h %h",rst,s_valid,command,
                      e_valid,evidence,m_ready,a_ready,expected_sr,expected_er,expected_grant,expected_proof,
                      expected_active,expected_live);
        end
        if(fields>0 || !$feof(file) || edges<15 || !grants || !proofs)
            $fatal(1,"incomplete self-match tape");
        $display("PASS exact self-match slots=%0d edges=%0d admission receipts=%0d evidence receipts=%0d",
                 SLOTS,edges,grants,proofs);
        $fclose(file);
        $finish;
    end
endmodule

`default_nettype wire
