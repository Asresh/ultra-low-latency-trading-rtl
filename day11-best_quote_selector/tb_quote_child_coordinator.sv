`timescale 1ns/1ps
`default_nettype none

module tb_quote_child_coordinator #(
    parameter integer VENUES=3,
    parameter integer BUNDLES=3
);
    localparam integer INSTRUMENTS=2, RES_SLOTS=3, TOKEN_W=5, RUN_W=8, PROOF_W=5,
                       TAG_W=8, PRICE_W=10, QTY_W=6, FEE_W=4, SEQ_W=5, TIME_W=7;
    localparam integer INST_W=$clog2(INSTRUMENTS+1), VENUE_W=$clog2(VENUES+1), SLOT_W=$clog2(RES_SLOTS+1);
    localparam integer CHILD_W=VENUE_W+PRICE_W+QTY_W+FEE_W+SEQ_W+TIME_W;
    localparam integer TOKEN_KEY_W=RUN_W+SLOT_W+TOKEN_W;
    localparam integer TX_W=TOKEN_KEY_W+TAG_W+INST_W+1+CHILD_W;
    localparam integer TOTAL_W=QTY_W+$clog2(VENUES);
    localparam integer PARENT_W=TOKEN_KEY_W+TAG_W+INST_W+1+5*TOTAL_W+VENUES*(4+QTY_W);
    localparam integer EVIDENCE_W=3+TOKEN_KEY_W+VENUE_W+PROOF_W+2+QTY_W;
    localparam integer GRANT_INPUT_W=2+SLOT_W+TOKEN_W+TAG_W+INST_W+2*TIME_W+VENUES*CHILD_W;

    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [RUN_W-1:0] run_identity=0;
    logic [TIME_W-1:0] now_tick=0;
    logic grant_valid=0,e_valid=0,evidence_ready=0,parent_ready=0;
    logic [VENUES-1:0] tx_ready=0;
    logic [GRANT_INPUT_W-1:0] grant_bits=0;
    logic [EVIDENCE_W-4:0] proof_bits=0;
    wire grant_ready,grant_applicable,grant_buy,e_ready,evidence_valid,parent_valid;
    wire [1:0] intake_status,e_operation;
    wire [SLOT_W-1:0] grant_slot,e_slot;
    wire [TOKEN_W-1:0] grant_generation,e_generation;
    wire [TAG_W-1:0] grant_tag;
    wire [INST_W-1:0] grant_instrument;
    wire [VENUES*CHILD_W-1:0] grant_children;
    wire [TIME_W-1:0] send_lifetime,proof_lifetime;
    wire [VENUES-1:0] tx_valid,tx_applicable,venue_uncertain,venue_fault;
    wire [VENUES*TX_W-1:0] tx_payload;
    wire [RUN_W-1:0] e_run;
    wire [VENUE_W-1:0] e_venue;
    wire [PROOF_W-1:0] e_serial;
    wire [QTY_W-1:0] e_filled;
    wire [EVIDENCE_W-1:0] evidence_reply;
    wire [PARENT_W-1:0] parent_summary;

    assign {grant_applicable,grant_slot,grant_generation,grant_tag,grant_instrument,grant_buy,
            send_lifetime,proof_lifetime,grant_children}=grant_bits;
    assign {e_run,e_slot,e_generation,e_venue,e_serial,e_operation,e_filled}=proof_bits;
    quote_child_coordinator #(
        .INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.BUNDLES(BUNDLES),.RES_SLOTS(RES_SLOTS),.TOKEN_W(TOKEN_W),
        .RUN_W(RUN_W),.PROOF_W(PROOF_W),.TAG_W(TAG_W),.PRICE_W(PRICE_W),.QTY_W(QTY_W),
        .FEE_W(FEE_W),.SEQ_W(SEQ_W),.TIME_W(TIME_W)
    ) dut (.*);

    wire [VENUES-1:0] tx_fire=tx_valid & tx_ready & tx_applicable;
    wire [2:0] evidence_status=evidence_reply[EVIDENCE_W-1-:3];
    wire [TOTAL_W-1:0] parent_filled=parent_summary[VENUES*(QTY_W+4)+2*TOTAL_W+:TOTAL_W];
    wire [TOTAL_W-1:0] parent_expired=parent_summary[VENUES*(QTY_W+4)+TOTAL_W+:TOTAL_W];

    initial begin
        string vectors,wave;
        integer input_file,fields,samples,tx_count,evidence_count,parents;
        logic want_grant,want_er,want_ev,want_pv;
        logic [1:0] want_status;
        logic [VENUES-1:0] want_tx,want_app,want_uncertain,want_fault,held_tx;
        logic [VENUES*TX_W-1:0] want_payload,last_tx;
        logic [EVIDENCE_W-1:0] want_reply,last_e;
        logic [PARENT_W-1:0] want_summary,last_p;
        logic [GRANT_INPUT_W-2:0] last_grant;
        logic [EVIDENCE_W-4:0] last_proof;
        logic held_e,held_p,held_grant,held_proof;
        if(!$value$plusargs("vectors=%s",vectors)) $fatal(1,"missing child vectors");
        if($value$plusargs("waves=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_quote_child_coordinator);
        end
        input_file=$fopen(vectors,"r");
        if(!input_file) $fatal(1,"cannot open child vectors");
        {samples,tx_count,evidence_count,parents,held_tx,held_e,held_p,held_grant,held_proof}='0;
        @(negedge clk);
        fields=$fscanf(input_file,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                      rst,run_identity,now_tick,grant_valid,grant_bits,tx_ready,e_valid,proof_bits,evidence_ready,parent_ready,
                      want_grant,want_status,want_tx,want_app,want_payload,want_er,want_ev,want_reply,
                      want_pv,want_summary,want_uncertain,want_fault);
        while(fields==22) begin
            @(posedge clk);
            if({grant_ready,tx_valid,tx_applicable,e_ready,evidence_valid,parent_valid} !==
               {want_grant,want_tx,want_app,want_er,want_ev,want_pv} ||
               (!rst && {intake_status,venue_uncertain,venue_fault} !== {want_status,want_uncertain,want_fault}) ||
               (parent_valid && parent_summary!==want_summary) || (evidence_valid && evidence_reply!==want_reply))
                $fatal(1,"child cycle %0d controls got grant/status=%0d/%0d tx=%b use=%b ev=%b pv=%b expected %0d/%0d %b %b %b %b; summary: %h vs %h",
                       samples,grant_ready,intake_status,tx_valid,tx_applicable,evidence_valid,parent_valid,
                       want_grant,want_status,want_tx,want_app,want_ev,want_pv,parent_summary,want_summary);
            for(integer venue=0;venue<VENUES;venue=venue+1) begin
                if(tx_valid[venue] && tx_payload[venue*TX_W+:TX_W]!==want_payload[venue*TX_W+:TX_W])
                    $fatal(1,"child dispatch payload mismatch on venue %0d cycle %0d",venue,samples);
                if(!rst && held_tx[venue] &&
                   (!tx_valid[venue] || tx_payload[venue*TX_W+:TX_W]!==last_tx[venue*TX_W+:TX_W]))
                    $fatal(1,"held child offer changed");
                tx_count+=int'(tx_fire[venue]);
            end
            if(!rst && held_p && (!parent_valid || parent_summary!==last_p))
                $fatal(1,"held parent summary changed");
            if(!rst && held_e && (!evidence_valid || evidence_reply!==last_e))
                $fatal(1,"held evidence reply changed");
            if(!rst && held_grant && (!grant_valid || grant_bits[GRANT_INPUT_W-2:0]!==last_grant))
                $fatal(1,"vector producer changed a stalled grant");
            if(!rst && held_proof && (!e_valid || proof_bits!==last_proof))
                $fatal(1,"vector producer changed stalled evidence");
            held_tx=tx_valid & ~tx_ready;
            held_p=parent_valid && !parent_ready;
            held_e=evidence_valid && !evidence_ready;
            held_grant=grant_valid && !grant_ready && !rst;
            held_proof=e_valid && !e_ready && !rst;
            {last_grant,last_proof}={grant_bits[GRANT_INPUT_W-2:0],proof_bits};
            {last_tx,last_p,last_e}={tx_payload,parent_summary,evidence_reply};
            evidence_count+=int'(evidence_valid && evidence_ready);
            parents+=int'(parent_valid && parent_ready);
            samples++;
            @(negedge clk);
            fields=$fscanf(input_file,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                          rst,run_identity,now_tick,grant_valid,grant_bits,tx_ready,e_valid,proof_bits,evidence_ready,parent_ready,
                          want_grant,want_status,want_tx,want_app,want_payload,want_er,want_ev,want_reply,
                          want_pv,want_summary,want_uncertain,want_fault);
        end
        if(fields>0 || !$feof(input_file) || !tx_count || !evidence_count || !parents)
            $fatal(1,"incomplete child run");
        $display("PASS child coordinator venues=%0d cycles=%0d handoffs=%0d evidence=%0d parents=%0d",
                 VENUES,samples,tx_count,evidence_count,parents);
        $fclose(input_file);
        $finish;
    end
endmodule

`default_nettype wire
