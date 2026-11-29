`timescale 1ns/1ps
`default_nettype none

// Capture an explicitly paused credit ledger. Reconstruct outstanding debt
// from ownership rows before streaming a fixed image to a slow recorder.
module vector_credit_checkpoint #(
    parameter integer LANES=3,SLOTS=9,DESC_W=6,BYTE_W=12,GEN_W=12,RUN_W=12,
    parameter integer ID_W=16,DRAIN_MAX=32,
    localparam integer LANE_W=$clog2(LANES+1),SLOT_W=$clog2(SLOTS+1),
    localparam integer ROW_W=2+LANE_W+RUN_W+GEN_W+2*DESC_W+2*BYTE_W,
    localparam integer SUM_D_W=DESC_W+SLOT_W,SUM_B_W=BYTE_W+SLOT_W
) (
    input wire clk,rst,
    input wire cp_valid,
    output wire cp_ready,
    input wire [ID_W-1:0] cp_id,
    output wire checkpoint_paused,
    input wire ledger_drained,
    output wire [SLOT_W-1:0] inspect_slot,
    input wire [ROW_W-1:0] inspect_row,
    input wire [DESC_W-1:0] used_port_descriptors,
    input wire [BYTE_W-1:0] used_port_bytes,
    input wire [LANES*DESC_W-1:0] used_lane_descriptors,
    input wire [LANES*BYTE_W-1:0] used_lane_bytes,

    output wire image_valid,
    input wire image_ready,
    output wire [ID_W-1:0] image_id,
    output wire [SLOT_W-1:0] image_slot,
    output wire [ROW_W-1:0] image_row,
    output wire image_last,
    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output logic [2:0] done_status,
    output wire [SLOTS-1:0] done_live,done_bad_rows,
    output wire [LANES-1:0] done_bad_lanes,
    output wire [1:0] done_bad_port,
    output wire [DESC_W-1:0] done_native_d,
    output wire [BYTE_W-1:0] done_native_b,
    output wire [SUM_D_W-1:0] done_sum_d,
    output wire [SUM_B_W-1:0] done_sum_b,
    output wire [31:0] done_crc32
);
    localparam integer INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer WAIT_W=$clog2(DRAIN_MAX+1);
    localparam integer CRC_BITS=((ROW_W+7)/8)*8;
    localparam logic [2:0] VERIFIED=0,BAD_ID=1,DRAIN_TIMEOUT=2,BAD_ROW=3,BAD_TOTAL=4;
    typedef enum logic [2:0] {IDLE,DRAIN,COPY,CHECK,EMIT,REPORT} phase_t;
    phase_t phase;
    logic [ID_W-1:0] id,last_id;
    logic [INDEX_W-1:0] index;
    logic [WAIT_W-1:0] waited;
    logic [ROW_W-1:0] image [0:SLOTS-1];
    logic [SLOTS-1:0] active_rows,invalid_rows;
    logic [DESC_W-1:0] native_d;
    logic [BYTE_W-1:0] native_b;
    logic [LANES*DESC_W-1:0] native_lane_d;
    logic [LANES*BYTE_W-1:0] native_lane_b;
    logic [SUM_D_W-1:0] summed_d;
    logic [SUM_B_W-1:0] summed_b;
    logic [31:0] crc_state;
    logic has_image;

    wire good_id=cp_id!=0 && cp_id>last_id;
    wire request=cp_valid && cp_ready;
    wire terminal=index==INDEX_W'(SLOTS-1);
    wire row_active,row_published;
    wire [LANE_W-1:0] row_lane;
    wire [RUN_W-1:0] row_run;
    wire [GEN_W-1:0] row_generation;
    wire [DESC_W-1:0] row_allocated_d,row_progress_d;
    wire [BYTE_W-1:0] row_allocated_b,row_progress_b;
    assign {row_active,row_published,row_lane,row_run,row_generation,
            row_allocated_d,row_allocated_b,row_progress_d,row_progress_b}=inspect_row;
    wire valid_active=int'(row_lane)<LANES && row_published && row_run!=0 && row_generation!=0 &&
                      row_allocated_d!=0 && row_allocated_b!=0 &&
                      row_progress_d<=row_allocated_d && row_progress_b<=row_allocated_b &&
                      (row_progress_d!=row_allocated_d || row_progress_b!=row_allocated_b);
    wire valid_inactive={row_published,row_lane,row_run,row_allocated_d,row_allocated_b,
                         row_progress_d,row_progress_b}=='0;
    wire valid_row=row_active ? valid_active : valid_inactive;
    wire include_row=row_active && valid_active;
    wire [DESC_W-1:0] debt_d=row_allocated_d-row_progress_d;
    wire [BYTE_W-1:0] debt_b=row_allocated_b-row_progress_b;

    assign cp_ready=!rst && phase==IDLE;
    assign checkpoint_paused=!rst && ((request && good_id) || phase==DRAIN || phase==COPY);
    assign inspect_slot=SLOT_W'(index);
    assign image_valid=!rst && phase==EMIT;
    assign image_id=id;
    assign image_slot=SLOT_W'(index);
    assign image_row=image[index];
    assign image_last=terminal;
    assign done_valid=!rst && phase==REPORT;
    assign done_id=id;
    assign done_live=active_rows;
    assign done_bad_rows=invalid_rows;
    assign done_bad_port={summed_b!=SUM_B_W'(native_b),summed_d!=SUM_D_W'(native_d)};
    assign done_native_d=native_d;
    assign done_native_b=native_b;
    assign done_sum_d=summed_d;
    assign done_sum_b=summed_b;
    assign done_crc32=has_image ? ~crc_state : '0;

    function automatic logic [31:0] update_crc(input logic [31:0] previous,input logic [ROW_W-1:0] row);
        logic [31:0] value;
        logic [CRC_BITS-1:0] padded;
        begin
            value=previous;
            padded=CRC_BITS'(row);
            for(integer bit_index=0;bit_index<CRC_BITS;bit_index=bit_index+1)
                value=(value>>1)^((value[0]^padded[bit_index]) ? 32'hedb88320 : 32'd0);
            update_crc=value;
        end
    endfunction

    for(genvar lane=0;lane<LANES;lane=lane+1) begin : g_lane
        logic [SUM_D_W-1:0] lane_d;
        logic [SUM_B_W-1:0] lane_b;
        assign done_bad_lanes[lane]=lane_d!=SUM_D_W'(native_lane_d[lane*DESC_W+:DESC_W]) ||
                                    lane_b!=SUM_B_W'(native_lane_b[lane*BYTE_W+:BYTE_W]);
        always_ff @(posedge clk) begin
            if(rst || request)
                {lane_d,lane_b}<='0;
            else if(phase==COPY && include_row && row_lane==LANE_W'(lane)) begin
                lane_d<=lane_d+SUM_D_W'(debt_d);
                lane_b<=lane_b+SUM_B_W'(debt_b);
            end
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            phase<=IDLE;
            {id,last_id,index,waited,active_rows,invalid_rows,native_d,native_b,
             native_lane_d,native_lane_b,summed_d,summed_b,crc_state,has_image,done_status}<='0;
        end else begin
            case(phase)
                IDLE: if(request) begin
                    id<=cp_id;
                    {index,waited,active_rows,invalid_rows,native_d,native_b,
                     native_lane_d,native_lane_b,summed_d,summed_b,has_image}<='0;
                    crc_state<='1;
                    if(good_id) begin
                        last_id<=cp_id;
                        phase<=DRAIN;
                    end else begin
                        done_status<=BAD_ID;
                        phase<=REPORT;
                    end
                end
                DRAIN: if(ledger_drained) begin
                    {native_d,native_b,native_lane_d,native_lane_b}<=
                        {used_port_descriptors,used_port_bytes,used_lane_descriptors,used_lane_bytes};
                    phase<=COPY;
                end else if(waited==WAIT_W'(DRAIN_MAX-1)) begin
                    done_status<=DRAIN_TIMEOUT;
                    phase<=REPORT;
                end else
                    waited<=waited+1'b1;
                COPY: begin
                    image[index]<=inspect_row;
                    active_rows[index]<=row_active;
                    invalid_rows[index]<=!valid_row;
                    crc_state<=update_crc(crc_state,inspect_row);
                    if(include_row) begin
                        summed_d<=summed_d+SUM_D_W'(debt_d);
                        summed_b<=summed_b+SUM_B_W'(debt_b);
                    end
                    if(terminal) begin
                        index<='0;
                        has_image<=1;
                        phase<=CHECK;
                    end else
                        index<=index+1'b1;
                end
                CHECK: begin
                    done_status<=(|invalid_rows) ? BAD_ROW :
                                ((|done_bad_port) || (|done_bad_lanes)) ? BAD_TOTAL : VERIFIED;
                    phase<=EMIT;
                end
                EMIT: if(image_ready) begin
                    if(terminal)
                        phase<=REPORT;
                    else
                        index<=index+1'b1;
                end
                REPORT: if(done_ready)
                    phase<=IDLE;
                default: phase<=IDLE;
            endcase
        end
    end

`ifdef FORMAL_CREDIT_CHECKPOINT
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(int'(index)<SLOTS && int'(waited)<DRAIN_MAX);
            assert(!image_valid || (!checkpoint_paused && has_image));
            assert(!done_valid || !checkpoint_paused);
            assert(!done_valid || done_status!=VERIFIED ||
                   (has_image && invalid_rows=='0 && done_bad_lanes=='0 && done_bad_port=='0));
            if($past(image_valid && !image_ready))
                assert(image_valid && $stable({image_id,image_slot,image_row,image_last}));
            if($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_id,done_status,done_live,done_bad_rows,done_bad_lanes,
                                              done_bad_port,done_native_d,done_native_b,done_sum_d,done_sum_b,done_crc32}));
            if($past(image_valid && image_ready && !image_last))
                assert(image_valid && image_slot==$past(image_slot)+1'b1);
            if($past(phase==DRAIN && !ledger_drained && waited==WAIT_W'(DRAIN_MAX-1)))
                assert(done_valid && done_status==DRAIN_TIMEOUT && done_crc32==0);
            if($past(phase==COPY))
                assert(image[$past(index)]==$past(inspect_row));
            cover(done_valid && done_status==VERIFIED && done_live!=0);
            cover(done_valid && done_status==BAD_TOTAL);
            cover(done_valid && done_status==BAD_ROW);
            cover(done_valid && done_status==DRAIN_TIMEOUT);
        end
    end
`endif
endmodule

`default_nettype wire
