`timescale 1ns/1ps
`default_nettype none

// A read-only tap of native telemetry transfers. Keep a FIFO for eviction
// and an ordered copy for exact nearest-rank statistics within the window.
module latency_exact_window #(
    parameter integer DEPTH = 24,
    parameter integer EPOCH_W = 16,
    parameter integer COUNTER_W = 32,
    localparam integer COUNT_W = $clog2(DEPTH+1)
) (
    input wire clk,
    input wire rst,
    input wire sample_valid,
    input wire [319:0] sample_data,

    input wire cut_valid,
    output wire cut_ready,
    input wire [EPOCH_W-1:0] cut_expected_epoch,
    input wire [15:0] cut_tag,
    input wire [63:0] cut_tick,
    input wire [23:0] next_path,
    input wire [2:0] next_wild,
    input wire [63:0] next_limit,
    output logic [EPOCH_W-1:0] active_epoch,

    output wire m_valid,
    input wire m_ready,
    output logic [1:0] m_status,
    output logic [EPOCH_W-1:0] m_epoch,
    output logic [15:0] m_tag,
    output logic [63:0] m_tick,
    output logic [23:0] m_path,
    output logic [2:0] m_wild,
    output logic [63:0] m_limit,
    output logic [COUNT_W-1:0] m_retained,
    output logic [COUNT_W-1:0] m_overruns,
    output logic [COUNTER_W-1:0] m_seen,
    output logic [COUNTER_W-1:0] m_evicted,
    output logic m_counter_overflow,
    output logic [63:0] m_minimum,
    output logic [63:0] m_p50,
    output logic [63:0] m_p95,
    output logic [63:0] m_maximum
);
    localparam integer POS_W = DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam integer RANK_W = COUNT_W+7;
    localparam logic [1:0] OK=0, STALE=1, EXHAUSTED=2;

    wire [7:0] group_id=sample_data[316:309];
    wire [7:0] start_id=sample_data[292:285];
    wire [7:0] stop_id=sample_data[284:277];
    wire [63:0] duration=sample_data[127:64];
    wire [228:0] unused_report_fields={sample_data[308:293],sample_data[276:128],sample_data[63:0]};

    logic [23:0] path;
    logic [2:0] wild;
    logic [63:0] limit;
    logic [COUNT_W-1:0] retained, overrun_count;
    logic [COUNTER_W-1:0] seen, evicted;
    logic saturated, pending;
    logic [POS_W-1:0] oldest;
    logic [63:0] fifo [0:DEPTH-1];
    logic [63:0] ordered [0:DEPTH-1];
    logic [63:0] compacted [0:DEPTH-1];
    logic [63:0] sorted_next [0:DEPTH-1];

    wire tracked=!rst && sample_valid && sample_data[319:317]==3'd1 &&
                 (wild[2] || group_id==path[23:16]) &&
                 (wild[1] || start_id==path[15:8]) &&
                 (wild[0] || stop_id==path[7:0]);
    wire full=retained==COUNT_W'(DEPTH);
    wire evict=tracked && full;
    wire [COUNT_W-1:0] counted=retained+COUNT_W'(tracked && !full);
    wire expired_overrun=evict && fifo[oldest]>limit;
    wire new_overrun=tracked && duration>limit;
    wire [COUNT_W-1:0] counted_overruns=overrun_count-COUNT_W'(expired_overrun)+COUNT_W'(new_overrun);
    wire [COUNTER_W-1:0] counted_seen=seen+COUNTER_W'(tracked && !(&seen));
    wire [COUNTER_W-1:0] counted_evicted=evicted+COUNTER_W'(evict && !(&evicted));
    wire counted_saturation=saturated || (tracked && (&seen)) || (evict && (&evicted));

    assign m_valid=!rst && pending;
    assign cut_ready=!rst && (!pending || m_ready);
    wire take_cut=cut_valid && cut_ready;
    wire [1:0] cut_status=cut_expected_epoch!=active_epoch ? STALE :
                          (&active_epoch) ? EXHAUSTED : OK;
    wire rotate=take_cut && cut_status==OK;

    logic [POS_W-1:0] delete_at, insert_at;
    logic deletion_found, insertion_found;
    wire [COUNT_W-1:0] survivors=retained-COUNT_W'(evict);
    wire [RANK_W-1:0] scaled_p95=RANK_W'(95)*RANK_W'(counted)+RANK_W'(99);
    wire [POS_W-1:0] p50_index=POS_W'((counted-COUNT_W'(1))>>1);
    wire [POS_W-1:0] p95_index=POS_W'(scaled_p95/RANK_W'(100)-RANK_W'(1));
    wire [POS_W-1:0] last_index=POS_W'(counted-COUNT_W'(1));

    always @* begin : order_values
        delete_at='0;
        deletion_found=0;
        for(integer row=0;row<DEPTH;row=row+1)
            if(evict && !deletion_found && ordered[row]==fifo[oldest]) begin
                delete_at=POS_W'(row);
                deletion_found=1;
            end

        for(integer row=0;row<DEPTH;row=row+1) begin
            compacted[row]=ordered[row];
            if(row+1<DEPTH && evict && row>=int'(delete_at))
                compacted[row]=ordered[row+1];
        end

        insert_at=POS_W'(survivors);
        insertion_found=0;
        for(integer row=0;row<DEPTH;row=row+1)
            if(row<int'(survivors) && !insertion_found && compacted[row]>duration) begin
                insert_at=POS_W'(row);
                insertion_found=1;
            end

        for(integer row=0;row<DEPTH;row=row+1) begin
            sorted_next[row]=compacted[row];
            if(tracked && row==int'(insert_at))
                sorted_next[row]=duration;
            else if(row>0 && tracked && row>int'(insert_at))
                sorted_next[row]=compacted[row-1];
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {pending,active_epoch,path,retained,overrun_count,seen,evicted,saturated,oldest} <= '0;
            {wild,limit} <= '1;
            {m_status,m_epoch,m_tag,m_tick,m_path,m_wild,m_limit,m_retained,m_overruns,m_seen,
             m_evicted,m_counter_overflow,m_minimum,m_p50,m_p95,m_maximum} <= '0;
        end else begin
            if(cut_ready)
                pending<=cut_valid;
            if(take_cut) begin
                {m_status,m_epoch,m_tag,m_tick} <= {cut_status,active_epoch,cut_tag,cut_tick};
                {m_path,m_wild,m_limit} <= {path,wild,limit};
                {m_retained,m_overruns,m_seen,m_evicted,m_counter_overflow} <=
                    rotate ? {counted,counted_overruns,counted_seen,counted_evicted,counted_saturation} : '0;
                m_minimum<=rotate && counted!=0 ? sorted_next[0] : '0;
                m_p50<=rotate && counted!=0 ? sorted_next[p50_index] : '0;
                m_p95<=rotate && counted!=0 ? sorted_next[p95_index] : '0;
                m_maximum<=rotate && counted!=0 ? sorted_next[last_index] : '0;
            end
            if(rotate) begin
                active_epoch<=active_epoch+1'b1;
                {path,wild,limit}<={next_path,next_wild,next_limit};
                {retained,overrun_count,seen,evicted,saturated,oldest}<='0;
            end else if(tracked) begin
                {retained,overrun_count,seen,evicted,saturated}<=
                    {counted,counted_overruns,counted_seen,counted_evicted,counted_saturation};
                fifo[oldest]<=duration;
                oldest<=oldest==POS_W'(DEPTH-1) ? '0 : oldest+1'b1;
                for(integer row=0;row<DEPTH;row=row+1)
                    ordered[row]<=sorted_next[row];
            end
        end
    end

`ifdef FORMAL_WINDOW
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_status,m_epoch,m_tag,m_tick,m_path,m_wild,m_limit,
                    m_retained,m_overruns,m_seen,m_evicted,m_counter_overflow,m_minimum,m_p50,m_p95,m_maximum}));
            if($past(rotate))
                assert(active_epoch==$past(active_epoch)+1'b1 && retained==0);
            else
                assert($stable(active_epoch));
            assert(retained<=COUNT_W'(DEPTH) && overrun_count<=retained);
            if(evict)
                assert(deletion_found);
            for(integer row=1;row<DEPTH;row=row+1)
                if(row<int'(retained))
                    assert(ordered[row-1]<=ordered[row]);
            if(m_valid && m_status==OK && m_retained!=0)
                assert(m_minimum<=m_p50 && m_p50<=m_p95 && m_p95<=m_maximum && m_overruns<=m_retained);
            cover(evict && rotate);
            cover(m_valid && m_status==STALE);
            cover(m_valid && m_status==EXHAUSTED);
        end
    end
`endif
endmodule

`default_nettype wire
