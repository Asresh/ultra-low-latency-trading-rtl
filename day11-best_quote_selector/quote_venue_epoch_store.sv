`timescale 1ns/1ps
`default_nettype none

// Sequence a consolidated venue feed and publish a canonical cross-instrument
// book image in one edge. Other venues keep their normal read and update path.
module quote_venue_epoch_store #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    parameter integer PRICE_W=20,
    parameter integer QTY_W=14,
    parameter integer TIME_W=16,
    parameter integer SEQ_W=12,
    parameter integer TAG_W=16,
    parameter integer EPOCH_W=8,
    parameter integer INST_W=$clog2(INSTRUMENTS+1),
    parameter integer VENUE_W=$clog2(VENUES+1),
    localparam integer RECORD_W=2*(PRICE_W+QTY_W)+TIME_W+SEQ_W
) (
    input wire clk,rst,
    input wire [TIME_W-1:0] now_tick,

    input wire cmd_valid,
    output wire cmd_ready,
    input wire [2:0] cmd_op,
    input wire [VENUE_W-1:0] cmd_venue,
    input wire [INST_W-1:0] cmd_instrument,
    input wire [TAG_W-1:0] cmd_tag,
    input wire [EPOCH_W-1:0] cmd_epoch,
    input wire [SEQ_W-1:0] cmd_sequence,
    input wire cmd_present,
    input wire [PRICE_W-1:0] cmd_bid_price,cmd_ask_price,
    input wire [QTY_W-1:0] cmd_bid_qty,cmd_ask_qty,
    input wire [31:0] cmd_crc,

    output logic ack_valid,
    input wire ack_ready,
    output logic [TAG_W-1:0] ack_tag,
    output logic [3:0] ack_code,
    output logic [VENUE_W-1:0] ack_venue,
    output logic [EPOCH_W-1:0] ack_epoch,
    output logic [SEQ_W-1:0] ack_expected,
    output logic [INST_W-1:0] ack_rows,
    output wire [VENUES-1:0] venue_healthy,
    output wire [VENUES*EPOCH_W-1:0] venue_epochs,

    input wire [INST_W-1:0] read_instrument,
    output wire [VENUES-1:0] read_enabled,read_present,
    output wire [VENUES*RECORD_W-1:0] read_records
);
    localparam integer V_IDX=VENUES>1 ? $clog2(VENUES) : 1;
    localparam integer I_IDX=INSTRUMENTS>1 ? $clog2(INSTRUMENTS) : 1;
    localparam integer QUOTE_W=2*(PRICE_W+QTY_W);
    localparam integer EVENT_W=3+INST_W+QUOTE_W;
    localparam integer IMAGE_ROW_BITS=INST_W+1+QUOTE_W;
    localparam integer IMAGE_HEADER_BITS=VENUE_W+EPOCH_W+SEQ_W;
    localparam integer IMAGE_WORD_BITS=IMAGE_ROW_BITS>IMAGE_HEADER_BITS ? IMAGE_ROW_BITS : IMAGE_HEADER_BITS;
    localparam integer CRC_WORD_W=8*((IMAGE_WORD_BITS+7)/8);
    localparam logic [TIME_W-1:0] HALF={1'b1,{(TIME_W-1){1'b0}}};
    localparam logic [2:0] BEGIN_IMAGE=0, IMAGE_ROW=1, SEAL=2, ABORT_IMAGE=3,
                           LIVE_QUOTE=4, LIVE_DELETE=5, HEARTBEAT=6, FENCE=7;
    localparam logic [3:0] ACCEPTED=0, BAD_VENUE=1, BAD_KEY=2, BAD_SHAPE=3,
                          BAD_EPOCH=4, BUSY=5, NO_IMAGE=6, BAD_ROW=7, BAD_CRC=8,
                          PAUSED=9, DUPLICATE=10, GAP=11, CONFLICT=12, EXHAUSTED=13;
    localparam logic [31:0] CRC_POLY=32'hedb88320;

    logic [VENUES-1:0] healthy, active_bank, has_last;
    logic [EPOCH_W-1:0] epochs [0:VENUES-1];
    logic [SEQ_W-1:0] expected [0:VENUES-1];
    logic [EVENT_W-1:0] last_event [0:VENUES-1];

    logic [INSTRUMENTS-1:0] present [0:VENUES-1][0:1];
    logic [INSTRUMENTS-1:0] expired [0:VENUES-1][0:1];
    logic [RECORD_W-1:0] records [0:VENUES-1][0:1][0:INSTRUMENTS-1];

    logic image_open;
    logic [V_IDX-1:0] image_venue;
    logic [EPOCH_W-1:0] image_epoch;
    logic [SEQ_W-1:0] image_cursor;
    logic [INST_W-1:0] image_rows;
    logic [31:0] image_crc;

    function automatic logic [31:0] extend_crc(
        input logic [31:0] seed,
        input logic [CRC_WORD_W-1:0] word
    );
        logic [31:0] state;
        begin
            state=seed;
            for (integer bit_number=0;bit_number<CRC_WORD_W;bit_number=bit_number+1)
                state=(state>>1) ^ ((state[0] ^ word[bit_number]) ? CRC_POLY : 32'h0);
            extend_crc=state;
        end
    endfunction

    wire venue_ok=int'(cmd_venue)<VENUES;
    wire instrument_ok=int'(cmd_instrument)<INSTRUMENTS;
    wire [V_IDX-1:0] v=venue_ok ? V_IDX'(cmd_venue) : '0;
    wire [I_IDX-1:0] i=instrument_ok ? I_IDX'(cmd_instrument) : '0;
    wire bank=active_bank[v];
    wire image_mine=image_open && image_venue==v;
    wire [QUOTE_W-1:0] quote_payload={cmd_bid_qty,cmd_ask_qty,cmd_bid_price,cmd_ask_price};
    wire [EVENT_W-1:0] event_payload={cmd_op,cmd_instrument,quote_payload};
    wire good_quote=(cmd_bid_price==0)==(cmd_bid_qty==0) &&
                    (cmd_ask_price==0)==(cmd_ask_qty==0) &&
                    (cmd_bid_price!=0 || cmd_ask_price!=0) &&
                    (cmd_bid_price==0 || cmd_ask_price==0 || cmd_bid_price<=cmd_ask_price);
    wire no_quote=!cmd_present && quote_payload==0;
    wire empty_index=cmd_instrument==0;
    wire empty_control=no_quote && empty_index && cmd_sequence==0;
    wire last_sequence=cmd_sequence==expected[v]-SEQ_W'(1);

    logic [3:0] status;
    always_comb begin
        status=ACCEPTED;
        if (!venue_ok)
            status=BAD_VENUE;
        else begin
            case (cmd_op)
                BEGIN_IMAGE:
                    if (!no_quote || !empty_index || cmd_crc!=0)
                        status=BAD_SHAPE;
                    else if (image_open)
                        status=BUSY;
                    else if (&epochs[v])
                        status=EXHAUSTED;
                    else if (cmd_epoch!=epochs[v]+EPOCH_W'(1))
                        status=BAD_EPOCH;
                IMAGE_ROW:
                    if (!image_mine)
                        status=NO_IMAGE;
                    else if (cmd_epoch!=image_epoch)
                        status=BAD_EPOCH;
                    else if (!instrument_ok || cmd_instrument!=image_rows)
                        status=BAD_ROW;
                    else if ((cmd_present ? !good_quote : quote_payload!=0) ||
                             cmd_sequence!=0 || cmd_crc!=0)
                        status=BAD_SHAPE;
                SEAL:
                    if (!empty_control)
                        status=BAD_SHAPE;
                    else if (!image_mine || image_rows!=INST_W'(INSTRUMENTS))
                        status=NO_IMAGE;
                    else if (cmd_epoch!=image_epoch)
                        status=BAD_EPOCH;
                    else if (cmd_crc!=~image_crc)
                        status=BAD_CRC;
                ABORT_IMAGE:
                    if (!empty_control || cmd_crc!=0)
                        status=BAD_SHAPE;
                    else if (!image_mine)
                        status=NO_IMAGE;
                    else if (cmd_epoch!=image_epoch)
                        status=BAD_EPOCH;
                FENCE:
                    if (!empty_control || cmd_crc!=0)
                        status=BAD_SHAPE;
                    else if (cmd_epoch!=epochs[v])
                        status=BAD_EPOCH;
                default:
                    if (cmd_epoch!=epochs[v])
                        status=BAD_EPOCH;
                    else if (!healthy[v])
                        status=PAUSED;
                    else if (cmd_op!=HEARTBEAT && !instrument_ok)
                        status=BAD_KEY;
                    else if (cmd_crc!=0 || cmd_present ||
                             (cmd_op==LIVE_QUOTE ? !good_quote :
                              quote_payload!=0 || (cmd_op==HEARTBEAT && !empty_index)))
                        status=BAD_SHAPE;
                    else if (cmd_sequence==expected[v])
                        status=ACCEPTED;
                    else if (has_last[v] && last_sequence)
                        status=event_payload==last_event[v] ? DUPLICATE : CONFLICT;
                    else
                        status=GAP;
            endcase
        end
    end

    wire take=cmd_valid && cmd_ready;
    wire seal=take && cmd_op==SEAL && status==ACCEPTED;
    wire advance=take && status==ACCEPTED && cmd_op>=LIVE_QUOTE && cmd_op<=HEARTBEAT;
    wire addr_ok=int'(read_instrument)<INSTRUMENTS;
    wire [I_IDX-1:0] read_idx=addr_ok ? I_IDX'(read_instrument) : '0;
    assign cmd_ready=!rst && (!ack_valid || ack_ready);
    assign venue_healthy=rst ? '0 : healthy;

    for (genvar lane=0;lane<VENUES;lane=lane+1) begin : g_read_venue
        wire read_bank=active_bank[lane];
        wire [QUOTE_W-1:0] values;
        wire [SEQ_W-1:0] number;
        wire [TIME_W-1:0] time_saved;
        assign {number,time_saved,values}=records[lane][read_bank][read_idx];
        // A latched expiration cannot alias back to fresh after a full wrap.
        wire [TIME_W-1:0] report_time=expired[lane][read_bank][read_idx] ?
                                      now_tick-HALF : time_saved;
        assign read_enabled[lane]=addr_ok && venue_healthy[lane];
        assign read_present[lane]=addr_ok && present[lane][read_bank][read_idx];
        assign read_records[lane*RECORD_W +: RECORD_W]={number,report_time,values};
        assign venue_epochs[lane*EPOCH_W +: EPOCH_W]=epochs[lane];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {ack_valid,ack_tag,ack_code,ack_venue,ack_epoch,ack_expected,ack_rows} <= '0;
            {healthy,active_bank,has_last,image_open,image_venue,image_epoch,image_cursor,image_rows} <= '0;
            image_crc <= '1;
            for (integer lane=0;lane<VENUES;lane=lane+1) begin
                {epochs[lane],expected[lane],last_event[lane]} <= '0;
                for (integer copy=0;copy<2;copy=copy+1)
                    {present[lane][copy],expired[lane][copy]} <= '0;
            end
        end else begin
            if (ack_ready) ack_valid <= 0;
            for (integer lane=0;lane<VENUES;lane=lane+1)
                for (integer copy=0;copy<2;copy=copy+1)
                    for (integer row=0;row<INSTRUMENTS;row=row+1)
                        if (present[lane][copy][row] &&
                            (now_tick-records[lane][copy][row][QUOTE_W +: TIME_W])>=HALF)
                            expired[lane][copy][row] <= 1;
            if (take) begin
                {ack_valid,ack_tag,ack_code,ack_venue} <= {1'b1,cmd_tag,status,cmd_venue};
                ack_epoch <= !venue_ok ? '0 : seal ? image_epoch : epochs[v];
                ack_expected <= !venue_ok ? '0 : seal ? image_cursor :
                                expected[v]+SEQ_W'(advance);
                ack_rows <= !venue_ok ? '0 : status==ACCEPTED && cmd_op==IMAGE_ROW ?
                            image_rows+INST_W'(1) : image_mine ? image_rows : '0;
                if (status==GAP || status==CONFLICT)
                    healthy[v] <= 0;
                if (status==ACCEPTED)
                    case (cmd_op)
                        BEGIN_IMAGE: begin
                            {image_open,image_venue,image_epoch,image_cursor} <= {1'b1,v,cmd_epoch,cmd_sequence};
                            {image_rows,healthy[v]} <= '0;
                            {present[v][!bank],expired[v][!bank]} <= '0;
                            image_crc <= extend_crc('1,CRC_WORD_W'({cmd_venue,cmd_epoch,cmd_sequence}));
                        end
                        IMAGE_ROW: begin
                            image_rows <= image_rows+INST_W'(1);
                            image_crc <= extend_crc(image_crc,CRC_WORD_W'({cmd_instrument,cmd_present,quote_payload}));
                            present[v][!bank][i] <= cmd_present;
                            expired[v][!bank][i] <= 0;
                            records[v][!bank][i] <= {image_cursor,now_tick,quote_payload};
                        end
                        SEAL: begin
                            {epochs[v],expected[v]} <= {image_epoch,image_cursor};
                            {active_bank[v],healthy[v],has_last[v],image_open} <= {!bank,1'b1,1'b0,1'b0};
                        end
                        ABORT_IMAGE:
                            image_open <= 0;
                        FENCE: begin
                            healthy[v] <= 0;
                            if (image_mine) image_open <= 0;
                        end
                        LIVE_QUOTE,LIVE_DELETE,HEARTBEAT: begin
                            expected[v] <= expected[v]+SEQ_W'(1);
                            {last_event[v],has_last[v]} <= {event_payload,1'b1};
                            if (cmd_op!=HEARTBEAT) begin
                                present[v][bank][i] <= cmd_op==LIVE_QUOTE;
                                expired[v][bank][i] <= 0;
                                records[v][bank][i] <= {cmd_sequence,now_tick,quote_payload};
                            end
                        end
                        default: ;
                    endcase
            end
        end
    end

`ifdef FORMAL_VENUE_EPOCH
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized<=1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(ack_valid && !ack_ready))
                assert(ack_valid && $stable({ack_tag,ack_code,ack_venue,ack_epoch,ack_expected,ack_rows}));
            for (integer lane=0;lane<VENUES;lane=lane+1) begin
                if (!$past(seal && v==V_IDX'(lane)))
                    assert($stable({active_bank[lane],epochs[lane]}));
                if (!$past(seal && v==V_IDX'(lane)) && !$past(advance && v==V_IDX'(lane)))
                    assert($stable(expected[lane]));
                if ($past(take && v==V_IDX'(lane) && (status==GAP || status==CONFLICT)))
                    assert(!venue_healthy[lane]);
            end
            if (image_open)
                assert(!healthy[image_venue] && int'(image_rows)<=INSTRUMENTS);
            if (advance)
                assert(cmd_sequence==expected[v] && cmd_epoch==epochs[v] && healthy[v]);
            cover(seal);
            cover(take && status==DUPLICATE);
            cover(take && status==CONFLICT);
        end
    end
`endif
endmodule

`default_nettype wire
