`timescale 1ns/1ps
`default_nettype none

// Join native MATCH reports by logical tag and reference-domain epoch.
// Matching reports may arrive in any order, including the final stage first.
module latency_operation_attribution #(
    parameter integer STAGES=3,
    parameter integer ROWS=8,
    parameter integer EPOCH_W=8,
    parameter logic [63:0] WINDOW_TICKS=64'd256,
    parameter logic [63:0] HISTORY_TICKS=64'd64,
    parameter logic [63:0] MAX_SEAM_TICKS=64'd32,
    parameter logic [STAGES*24-1:0] PATH_KEYS='0,
    localparam integer STAGE_W=STAGES>1 ? $clog2(STAGES) : 1,
    localparam integer ROW_W=ROWS>1 ? $clog2(ROWS) : 1,
    localparam integer OCC_W=$clog2(ROWS+1)
) (
    input wire clk,rst,
    input wire [63:0] now_tick,
    input wire active,
    input wire [EPOCH_W-1:0] active_epoch,
    input wire sample_valid,
    input wire [EPOCH_W-1:0] sample_epoch,
    input wire [319:0] sample_data,
    output logic [2:0] sample_status,
    output wire topology_valid,
    output logic [OCC_W-1:0] occupied_rows,
    output wire [255:0] sample_counts,

    output wire m_valid,
    input wire m_ready,
    output wire [2:0] m_status,
    output wire [EPOCH_W-1:0] m_epoch,
    output wire [15:0] m_tag,
    output wire [STAGES-1:0] m_present,
    output wire [63:0] m_closed_tick,
    output wire [63:0] m_span,m_stage_sum,m_seam_sum,m_peak_ticks,
    output wire [STAGE_W-1:0] m_peak_stage,
    output wire [STAGES*64-1:0] m_starts,m_stops,m_stage_ticks,
    output wire [(STAGES-1)*64-1:0] m_seams,
    output wire [STAGES-2:0] m_seams_present
);
    localparam integer SUM_W=64+$clog2(2*STAGES);
    localparam logic [1:0] EMPTY=0, OPEN=1, CLOSED=2, HISTORY=3;
    localparam logic [2:0] IGNORED=0, STORED=1, DUPLICATE=2, CONFLICT=3,
                           INVALID=4, STALE=5, NO_SPACE=6, TOO_LATE=7;
    localparam logic [2:0] COMPLETE=0, EXPIRED=1, FENCED=2, CONTRADICT=3, BAD_CHAIN=4;

    function automatic logic [STAGES*24-1:0] default_paths();
        logic [STAGES*24-1:0] result;
        for(integer stage=0;stage<STAGES;stage=stage+1)
            result[stage*24+:24]={8'(stage+1),8'(stage),8'(stage+1)};
        return result;
    endfunction
    localparam logic [STAGES*24-1:0] ROUTE=PATH_KEYS=='0 ? default_paths() : PATH_KEYS;

    function automatic logic valid_paths();
        logic valid;
        valid=WINDOW_TICKS!=0 && !WINDOW_TICKS[63] && !HISTORY_TICKS[63] && !MAX_SEAM_TICKS[63];
        for(integer stage=0;stage<STAGES;stage=stage+1) begin
            if(ROUTE[stage*24+8+:8]==ROUTE[stage*24+:8])
                valid=0;
            if(stage>0 && ROUTE[stage*24+8+:8]!=ROUTE[(stage-1)*24+:8])
                valid=0;
            for(integer earlier=0;earlier<stage;earlier=earlier+1)
                if(ROUTE[stage*24+16+:8]==ROUTE[earlier*24+16+:8])
                    valid=0;
        end
        return valid;
    endfunction
    assign topology_valid=valid_paths();

    logic [1:0] life [0:ROWS-1];
    logic [15:0] tags [0:ROWS-1];
    logic [EPOCH_W-1:0] epochs [0:ROWS-1];
    logic [STAGES-1:0] mask [0:ROWS-1];
    logic [63:0] born [0:ROWS-1], closed_at [0:ROWS-1];
    logic [2:0] terminal [0:ROWS-1];
    logic [63:0] starts [0:ROWS-1][0:STAGES-1], stops [0:ROWS-1][0:STAGES-1];
    logic [63:0] durations [0:ROWS-1][0:STAGES-1];
    logic [63:0] span [0:ROWS-1], work_ticks [0:ROWS-1], seam_ticks [0:ROWS-1], peak [0:ROWS-1];
    logic [STAGE_W-1:0] peak_stage [0:ROWS-1];
    wire [ROWS-1:0] out_of_time, old_epoch;

    wire [23:0] sample_path={sample_data[316:309],sample_data[292:277]};
    wire [15:0] sample_tag=sample_data[308:293];
    wire [63:0] raw_start=sample_data[255:192], raw_stop=sample_data[191:128];
    wire [63:0] raw_duration=sample_data[127:64], report_tick=sample_data[63:0];
    wire raw_ok=sample_data[276:256]==0 && !raw_duration[63] && raw_stop-raw_start==raw_duration &&
                $signed(now_tick-report_tick)>=0 && $signed(report_tick-raw_stop)>=0;
    logic routed, hit, space, result_found, held;
    logic [STAGE_W-1:0] target_stage;
    logic [ROW_W-1:0] found_row, free_row, result_slot, held_slot, result_cursor;
    wire [ROW_W-1:0] result_index=held ? held_slot : result_slot;
    wire [ROW_W-1:0] store_index=hit ? found_row : free_row;
    wire [STAGES-1:0] next_mask=(hit ? mask[found_row] : {STAGES{1'b0}}) |
                                      (STAGES'(1)<<target_stage);
    wire same_endpoints=starts[found_row][target_stage]==raw_start &&
                        stops[found_row][target_stage]==raw_stop &&
                        durations[found_row][target_stage]==raw_duration;

    logic [63:0] staged_starts [0:STAGES-1], staged_stops [0:STAGES-1];
    logic [63:0] segment, handover;
    logic [SUM_W-1:0] calc_work,calc_seams,calc_total;
    logic [63:0] calc_span,calc_peak;
    logic [STAGE_W-1:0] calc_peak_stage;
    logic coherent;

    assign m_valid=!rst && (held || result_found);
    assign m_status=terminal[result_index];
    assign m_epoch=epochs[result_index];
    assign m_tag=tags[result_index];
    assign m_present=mask[result_index];
    assign m_closed_tick=closed_at[result_index];
    assign m_span=span[result_index];
    assign m_stage_sum=work_ticks[result_index];
    assign m_seam_sum=seam_ticks[result_index];
    assign m_peak_ticks=peak[result_index];
    assign m_peak_stage=peak_stage[result_index];

    always @* begin : lookup
        integer at;
        {routed,hit,space,result_found,target_stage,found_row,free_row,result_slot,occupied_rows}='0;
        for(integer stage=0;stage<STAGES;stage=stage+1)
            if(sample_path==ROUTE[stage*24+:24]) begin
                routed=1;
                target_stage=STAGE_W'(stage);
            end
        for(integer row=0;row<ROWS;row=row+1) begin
            if(life[row]==EMPTY) begin
                if(!space)
                    free_row=ROW_W'(row);
                space=1;
            end else begin
                occupied_rows=occupied_rows+1'b1;
                if(tags[row]==sample_tag && epochs[row]==sample_epoch) begin
                    found_row=ROW_W'(row);
                    hit=1;
                end
            end
        end
        for(integer offset=0;offset<ROWS;offset=offset+1) begin
            at=int'(result_cursor)+offset;
            if(at>=ROWS)
                at=at-ROWS;
            if(!result_found && life[at]==CLOSED) begin
                result_found=1;
                result_slot=ROW_W'(at);
            end
        end
    end

    always @* begin
        sample_status=IGNORED;
        if(!rst && sample_valid && sample_data[319:317]==1 && routed && topology_valid) begin
            if(!active || sample_epoch!=active_epoch)
                sample_status=STALE;
            else if(!raw_ok)
                sample_status=INVALID;
            else if(hit && (life[found_row]!=OPEN || out_of_time[found_row]))
                sample_status=TOO_LATE;
            else if(hit && mask[found_row][target_stage])
                sample_status=same_endpoints ? DUPLICATE : CONFLICT;
            else if(!hit && !space)
                sample_status=NO_SPACE;
            else
                sample_status=STORED;
        end
    end

    // Calculate one candidate completion each edge, after inserting its
    // final observation into the original stage positions.
    always @* begin : reconstruct
        {calc_work,calc_seams,calc_peak,calc_peak_stage,segment,handover}='0;
        coherent=1;
        for(integer stage=0;stage<STAGES;stage=stage+1) begin
            staged_starts[stage]=stage==int'(target_stage) ? raw_start : starts[found_row][stage];
            staged_stops[stage]=stage==int'(target_stage) ? raw_stop : stops[found_row][stage];
            segment=staged_stops[stage]-staged_starts[stage];
            calc_work=calc_work+SUM_W'(segment);
            if(segment>calc_peak) begin
                calc_peak=segment;
                calc_peak_stage=STAGE_W'(stage);
            end
            if(stage>0) begin
                handover=staged_starts[stage]-staged_stops[stage-1];
                if(handover[63] || handover>MAX_SEAM_TICKS)
                    coherent=0;
                calc_seams=calc_seams+SUM_W'(handover);
            end
        end
        calc_span=staged_stops[STAGES-1]-staged_starts[0];
        calc_total=calc_work+calc_seams;
        coherent=coherent && (calc_total[SUM_W-1:63]==0) && (calc_total==SUM_W'(calc_span));
    end

    for(genvar stage=0;stage<STAGES;stage=stage+1) begin : views
        assign m_starts[64*stage+:64]=m_present[stage] ? starts[result_index][stage] : '0;
        assign m_stops[64*stage+:64]=m_present[stage] ? stops[result_index][stage] : '0;
        assign m_stage_ticks[64*stage+:64]=m_present[stage] ? durations[result_index][stage] : '0;
        if(stage<STAGES-1) begin : seam
            assign m_seams_present[stage]=m_present[stage] && m_present[stage+1];
            assign m_seams[64*stage+:64]=m_seams_present[stage] ?
                starts[result_index][stage+1]-stops[result_index][stage] : '0;
        end
    end

    for(genvar row=0;row<ROWS;row=row+1) begin : slots
        wire [63:0] age_now=now_tick-born[row], history_age=now_tick-closed_at[row];
        assign out_of_time[row]=age_now[63] || age_now>=WINDOW_TICKS;
        assign old_epoch[row]=!active || epochs[row]!=active_epoch;
        wire bind_stage=sample_status==STORED && store_index==ROW_W'(row);
        wire inconsistent=sample_status==CONFLICT && found_row==ROW_W'(row);

        always_ff @(posedge clk) begin
            if(rst) begin
                life[row]<=EMPTY;
                mask[row]<='0;
                epochs[row]<='0;
                tags[row]<='0;
                born[row]<='0;
                closed_at[row]<='0;
                terminal[row]<='0;
                span[row]<='0;
                work_ticks[row]<='0;
                seam_ticks[row]<='0;
                peak[row]<='0;
                peak_stage[row]<='0;
            end else if(bind_stage) begin
                if(life[row]==EMPTY) begin
                    epochs[row]<=sample_epoch;
                    tags[row]<=sample_tag;
                    born[row]<=now_tick;
                    span[row]<='0;
                    work_ticks[row]<='0;
                    seam_ticks[row]<='0;
                    peak[row]<='0;
                    peak_stage[row]<='0;
                end
                mask[row]<=next_mask;
                life[row]<=OPEN;
                if(&next_mask) begin
                    life[row]<=CLOSED;
                    closed_at[row]<=now_tick;
                    terminal[row]<=coherent ? COMPLETE : BAD_CHAIN;
                    span[row]<=coherent ? calc_span : '0;
                    work_ticks[row]<=coherent ? 64'(calc_work) : '0;
                    seam_ticks[row]<=coherent ? 64'(calc_seams) : '0;
                    peak[row]<=coherent ? calc_peak : '0;
                    peak_stage[row]<=coherent ? calc_peak_stage : '0;
                end
            end else if(life[row]==OPEN && (old_epoch[row] || out_of_time[row] || inconsistent)) begin
                life[row]<=CLOSED;
                closed_at[row]<=now_tick;
                terminal[row]<=old_epoch[row] ? FENCED : out_of_time[row] ? EXPIRED : CONTRADICT;
            end else if(life[row]==CLOSED && m_valid && m_ready && result_index==ROW_W'(row)) begin
                life[row]<=HISTORY;
            end else if(life[row]==HISTORY && (old_epoch[row] || history_age[63] || history_age>=HISTORY_TICKS)) begin
                life[row]<=EMPTY;
            end
        end

        for(genvar stage=0;stage<STAGES;stage=stage+1) begin : intervals
            always_ff @(posedge clk) begin
                if(rst) begin
                    starts[row][stage]<='0;
                    stops[row][stage]<='0;
                    durations[row][stage]<='0;
                end else if(bind_stage && target_stage==STAGE_W'(stage)) begin
                    starts[row][stage]<=raw_start;
                    stops[row][stage]<=raw_stop;
                    durations[row][stage]<=raw_duration;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {held,held_slot,result_cursor}<='0;
        end else if(m_valid) begin
            if(m_ready) begin
                held<=0;
                result_cursor<=result_index==ROW_W'(ROWS-1) ? '0 : result_index+1'b1;
            end else if(!held) begin
                held<=1;
                held_slot<=result_index;
            end
        end
    end

    for(genvar code=0;code<8;code=code+1) begin : census
        logic [31:0] count;
        always_ff @(posedge clk) begin
            if(rst)
                count<='0;
            else if(sample_valid && sample_status==3'(code) && !(&count))
                count<=count+1'b1;
        end
        assign sample_counts[32*code+:32]=count;
    end

`ifdef FORMAL_OPERATION
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(occupied_rows<=OCC_W'(ROWS));
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_status,m_epoch,m_tag,m_present,m_closed_tick,m_span,m_stage_sum,
                    m_seam_sum,m_peak_ticks,m_peak_stage,m_starts,m_stops,m_stage_ticks,m_seams,m_seams_present}));
            if(m_valid && m_status==COMPLETE) begin
                assert((&m_present) && (&m_seams_present));
                assert({1'b0,m_span}=={1'b0,m_stage_sum}+{1'b0,m_seam_sum});
                assert(m_peak_ticks<=m_stage_sum);
            end
            if(sample_status==STORED)
                assert(sample_valid && raw_ok && active && sample_epoch==active_epoch);
            for(integer a=0;a<ROWS;a=a+1)
                for(integer b=a+1;b<ROWS;b=b+1)
                    if(life[a]!=EMPTY && life[b]!=EMPTY)
                        assert({epochs[a],tags[a]}!={epochs[b],tags[b]});
            cover(m_valid && m_status==COMPLETE);
            cover(m_valid && m_status==FENCED);
            cover(m_valid && m_status==BAD_CHAIN);
            cover(sample_status==DUPLICATE);
        end
    end
`endif
endmodule

`default_nettype wire
