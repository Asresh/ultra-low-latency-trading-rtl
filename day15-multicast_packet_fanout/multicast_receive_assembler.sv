`timescale 1ns/1ps
`default_nettype none

// Convert a native framed live stream to the receiver's atomic packet input.
module multicast_receive_assembler #(
    parameter integer MAX_BEATS=4, DATA_BYTES=4, SEQUENCE_W=32, EPOCH_W=16, SESSION_W=24, TAG_W=16,
    localparam integer COUNT_W=$clog2(MAX_BEATS+1),
    localparam integer KEEP_W=MAX_BEATS*DATA_BYTES,
    localparam integer DATA_W=8*KEEP_W,
    localparam integer FRAME_W=TAG_W+COUNT_W+KEEP_W+DATA_W
)(
    input wire clk,rst,
    input wire s_valid,
    output wire s_ready,
    input wire s_first,s_last,s_gap,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [SESSION_W-1:0] s_session,
    input wire [SEQUENCE_W-1:0] s_sequence,s_resume,
    input wire [TAG_W-1:0] s_tag,
    input wire [DATA_BYTES-1:0] s_keep,
    input wire [8*DATA_BYTES-1:0] s_data,
    output wire l_valid,
    input wire l_ready,
    output logic [EPOCH_W-1:0] l_epoch,
    output logic [SESSION_W-1:0] l_session,
    output logic [SEQUENCE_W-1:0] l_sequence,l_resume,
    output logic l_gap,
    output logic [FRAME_W-1:0] l_frame
);
    logic pending,collecting,malformed;
    logic [EPOCH_W-1:0] frame_epoch;
    logic [SESSION_W-1:0] frame_session;
    logic [SEQUENCE_W-1:0] frame_sequence;
    logic [TAG_W-1:0] frame_tag;
    logic [COUNT_W-1:0] count;
    logic [KEEP_W-1:0] keeps,next_keeps;
    logic [DATA_W-1:0] words,next_words;
    wire [COUNT_W-1:0] at=collecting ? count : '0;
    wire same_context={s_epoch,s_session,s_sequence,s_tag}=={frame_epoch,frame_session,frame_sequence,frame_tag};
    wire good_data=!s_gap && (s_first==!collecting) && (!collecting || same_context) &&
        s_resume==0 && s_keep!=0 && (s_keep & (s_keep+1'b1))==0 &&
        (s_last || (&s_keep)) && int'(at)<MAX_BEATS;
    wire good_gap=!collecting && s_gap && s_first && s_last && s_resume>s_sequence &&
        {s_tag,s_keep,s_data}==0;
    wire valid_record=(!collecting || !malformed) && (good_data || good_gap);
    assign s_ready=!rst && (!pending || l_ready);
    assign l_valid=!rst && pending;

    always @* begin
        next_keeps=collecting ? keeps : '0;
        next_words=collecting ? words : '0;
        if(good_data) begin
            next_keeps[int'(at)*DATA_BYTES+:DATA_BYTES]=s_keep;
            for(integer lane=0;lane<DATA_BYTES;lane=lane+1)
                next_words[8*(int'(at)*DATA_BYTES+lane)+:8]=s_keep[lane] ? s_data[lane*8+:8] : '0;
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {pending,collecting,malformed,frame_epoch,frame_session,frame_sequence,frame_tag,count}<='0;
            {l_epoch,l_session,l_sequence,l_resume,l_gap,l_frame,keeps,words}<='0;
        end else begin
            if(l_ready)
                pending<=0;
            if(s_valid && s_ready) begin
                if(s_last) begin
                    pending<=1;
                    collecting<=0;
                    {l_epoch,l_session,l_sequence}<=collecting ?
                        {frame_epoch,frame_session,frame_sequence} : {s_epoch,s_session,s_sequence};
                    l_gap<=good_gap;
                    l_resume<=good_gap ? s_resume : '0;
                    l_frame<=(valid_record && !good_gap) ?
                        {collecting ? frame_tag : s_tag,at+1'b1,next_keeps,next_words} : '0;
                end else begin
                    collecting<=1;
                    malformed<=!valid_record;
                    if(!collecting)
                        {frame_epoch,frame_session,frame_sequence,frame_tag}<={s_epoch,s_session,s_sequence,s_tag};
                    {keeps,words}<={next_keeps,next_words};
                    if(int'(at)<MAX_BEATS)
                        count<=at+1'b1;
                end
            end
        end
    end
endmodule

`default_nettype wire
