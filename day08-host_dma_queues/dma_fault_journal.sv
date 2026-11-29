`timescale 1ns/1ps
`default_nettype none

// Independent bounded journals for each bank and each fabric direction.
// Capturing evidence never holds AXI progress.
module dma_fault_journal #(
    parameter integer BANKS=3,DEPTH=4,SEQ_W=24,DROP_W=16,
    localparam integer BANK_W=BANKS>1 ? $clog2(BANKS) : 1,
    localparam integer EVENT_W=282+BANK_W,DOMAINS=2*(BANKS+1),
    localparam integer COUNT_W=$clog2(DEPTH+1)
) (
    input wire clk,reset,
    input wire [31:0] run_identity,
    input wire [1:0] event_valid,event_fabric,
    input wire [1:0][BANK_W-1:0] event_bank,
    input wire [1:0][EVENT_W-1:0] event_payload,
    input wire ctl_valid,
    output wire ctl_ready,
    input wire [1:0] ctl_op,
    input wire ctl_fabric,ctl_write,
    input wire [BANK_W-1:0] ctl_bank,
    input wire [31:0] ctl_run,
    input wire [SEQ_W-1:0] ctl_sequence,
    output wire report_valid,
    input wire report_ready,
    output logic [2:0] report_status,
    output logic [1:0] report_op,
    output logic report_fabric,report_write,
    output logic [BANK_W-1:0] report_bank,
    output logic [31:0] report_run,
    output logic [SEQ_W-1:0] report_sequence,
    output logic [COUNT_W-1:0] report_count,
    output logic [DROP_W-1:0] report_drops,
    output logic report_exhausted,
    output logic [EVENT_W-1:0] report_payload,
    output logic [31:0] active_run,
    output wire [DOMAINS-1:0] pending_domains,overflow_domains,exhausted_domains
);
    localparam integer INDEX_W=$clog2(DOMAINS),PTR_W=DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam logic [1:0] PEEK=0,ACK=1,STATUS=2;
    localparam logic [2:0] OK=0,BAD_ADDRESS=1,BAD_RUN=2,BAD_OP=3,EMPTY=4,STALE=5;
    logic report_pending;
    wire [COUNT_W-1:0] count [0:DOMAINS-1];
    wire [DROP_W-1:0] drops [0:DOMAINS-1];
    wire [SEQ_W-1:0] head_sequence [0:DOMAINS-1];
    wire [EVENT_W-1:0] head_event [0:DOMAINS-1];

    wire valid_address=ctl_fabric ? ctl_bank==0 : int'(ctl_bank)<BANKS;
    wire valid_run=ctl_run!=0 && ctl_run==active_run;
    wire valid_op=(ctl_op==ACK && ctl_sequence!=0) ||
                  ((ctl_op==PEEK || ctl_op==STATUS) && ctl_sequence==0);
    wire [INDEX_W-1:0] source=INDEX_W'(ctl_fabric ? 2*BANKS+int'(ctl_write) :
                                                      2*int'(ctl_bank)+int'(ctl_write));
    wire [INDEX_W-1:0] selected=valid_address ? source : '0;
    wire present=pending_domains[selected];
    wire [2:0] ctl_status=!valid_address ? BAD_ADDRESS : !valid_run ? BAD_RUN : !valid_op ? BAD_OP :
        ctl_op==STATUS ? OK : !present ? EMPTY :
        (ctl_op==ACK && ctl_sequence!=head_sequence[selected]) ? STALE : OK;
    wire control_take=ctl_valid && ctl_ready;
    wire pop=control_take && ctl_status==OK && ctl_op==ACK;
    assign ctl_ready=!reset && (!report_pending || report_ready);
    assign report_valid=!reset && report_pending;

    function automatic logic [PTR_W-1:0] advance(input logic [PTR_W-1:0] pointer);
        advance=pointer==PTR_W'(DEPTH-1) ? '0 : pointer+1'b1;
    endfunction

    for(genvar domain=0;domain<DOMAINS;domain++) begin : g_journal
        localparam integer DIRECTION=domain%2,BANK=domain/2;
        wire selected_fabric=event_fabric[DIRECTION] || int'(event_bank[DIRECTION])>=BANKS;
        wire observed=event_valid[DIRECTION] &&
            (BANK==BANKS ? selected_fabric : !selected_fabric && event_bank[DIRECTION]==BANK_W'(BANK));
        wire remove=pop && selected==INDEX_W'(domain);
        logic [COUNT_W-1:0] size;
        logic [DROP_W-1:0] lost;
        logic [SEQ_W-1:0] latest;
        logic [PTR_W-1:0] read_at,write_at;
        logic [SEQ_W+EVENT_W-1:0] entries [0:DEPTH-1];
        wire room=size!=COUNT_W'(DEPTH) || remove;
        wire store=observed && room && !(&latest);
        assign count[domain]=size;
        assign drops[domain]=lost;
        assign {head_sequence[domain],head_event[domain]}=size!=0 ? entries[read_at] : '0;
        assign pending_domains[domain]=size!=0;
        assign overflow_domains[domain]=lost!=0;
        assign exhausted_domains[domain]=&latest;

        always_ff @(posedge clk) begin
            if(reset)
                {size,lost,latest,read_at,write_at}<='0;
            else begin
                if(remove)
                    read_at<=advance(read_at);
                if(store) begin
                    latest<=latest+1'b1;
                    entries[write_at]<={(latest+1'b1),event_payload[DIRECTION]};
                    write_at<=advance(write_at);
                end else if(observed && !(&lost))
                    lost<=lost+1'b1;
                size<=size+COUNT_W'(store)-COUNT_W'(remove);
            end
        end

`ifdef FORMAL_FAULT_JOURNAL
        logic sampled=0;
        always_ff @(posedge clk) begin
            sampled<=1;
            if(sampled && !reset && !$past(reset)) begin
                assert(int'(size)<=DEPTH && int'(read_at)<DEPTH && int'(write_at)<DEPTH);
                assert(!remove || (size!=0 && head_sequence[domain]==ctl_sequence && ctl_run==active_run));
                assert(size==($past(size)+COUNT_W'($past(store))-COUNT_W'($past(remove))));
                if($past(store))
                    assert(latest==$past(latest)+1'b1);
                else
                    assert($stable(latest));
                if($past(observed && !store && !(&lost)))
                    assert(lost==$past(lost)+1'b1);
                else
                    assert($stable(lost));
                if($past(size==COUNT_W'(DEPTH) && store && remove))
                    assert(size==COUNT_W'(DEPTH));
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if(reset) begin
            active_run<=run_identity;
            {report_pending,report_status,report_op,report_fabric,report_write,report_bank,report_run,
             report_sequence,report_count,report_drops,report_exhausted,report_payload}<='0;
        end else if(ctl_ready) begin
            report_pending<=ctl_valid;
            if(control_take) begin
                {report_status,report_op,report_fabric,report_write,report_bank,report_run}<=
                    {ctl_status,ctl_op,ctl_fabric,ctl_write,ctl_bank,active_run};
                {report_sequence,report_count,report_drops,report_exhausted}<=valid_address && valid_run ?
                    {head_sequence[selected],count[selected],drops[selected],exhausted_domains[selected]} : '0;
                report_payload<=ctl_status==OK && ctl_op!=STATUS ? head_event[selected] : '0;
            end
        end
    end

`ifdef FORMAL_FAULT_JOURNAL
    logic formal_started=0;
    always_ff @(posedge clk) begin
        formal_started<=1;
        if(!formal_started)
            assume(reset);
        if(formal_started && !reset && !$past(reset)) begin
            assert($stable(active_run));
            if($past(report_valid && !report_ready))
                assert(report_valid && $stable({report_status,report_op,report_fabric,report_write,
                       report_bank,report_run,report_sequence,report_count,report_drops,report_exhausted,report_payload}));
            if($past(control_take))
                assert(report_valid && report_status==$past(ctl_status));
            if($past(pop))
                assert(report_valid && report_payload==$past(head_event[selected]));
            cover(pop);
            cover(control_take && ctl_status==STALE);
            cover(event_valid=='1 && pending_domains!='0);
            cover(|overflow_domains);
            cover(|exhausted_domains);
        end
    end
`endif
endmodule

`default_nettype wire
