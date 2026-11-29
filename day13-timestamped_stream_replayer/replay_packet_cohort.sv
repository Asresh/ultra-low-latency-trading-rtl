`timescale 1ns/1ps
`default_nettype none

// Stage one complete tape packet per selected lane, then expose all first
// beats from a shared start boundary. Sinks advance independently afterward.
module replay_packet_cohort #(
    parameter integer LANES = 3,
    parameter integer DEPTH = 8,
    parameter integer DATA_W = 64,
    parameter integer RUN_W = 16,
    parameter integer TIME_W = 32,
    parameter integer DELAY_W = 16,
    localparam integer KEEP_W = DATA_W/8,
    localparam integer COUNT_W = $clog2(DEPTH+1)
) (
    input wire clk,
    input wire rst,
    input wire s_begin_valid,
    output wire s_begin_ready,
    input wire [15:0] s_experiment,
    input wire [LANES-1:0] s_members,
    input wire [LANES*RUN_W-1:0] s_runs,
    input wire [TIME_W-1:0] s_release,
    input wire [TIME_W-1:0] s_prepare_ticks,
    output logic [TIME_W-1:0] wall_tick,

    input wire [LANES-1:0] i_valid,
    output wire [LANES-1:0] i_ready,
    input wire [LANES-1:0] i_first,
    input wire [LANES-1:0] i_last,
    input wire [LANES*RUN_W-1:0] i_run,
    input wire [LANES*DATA_W-1:0] i_data,
    input wire [LANES*KEEP_W-1:0] i_keep,
    input wire [LANES*DELAY_W-1:0] i_delay,

    output wire [LANES-1:0] m_valid,
    input wire [LANES-1:0] m_ready,
    output wire [LANES-1:0] m_first,
    output wire [LANES-1:0] m_last,
    output wire [LANES*RUN_W-1:0] m_run,
    output wire [LANES*DATA_W-1:0] m_data,
    output wire [LANES*KEEP_W-1:0] m_keep,
    output wire [LANES*DELAY_W-1:0] m_delay,
    output logic launched,
    output logic [TIME_W-1:0] launch_tick,

    output wire done_valid,
    input wire done_ready,
    output logic [15:0] done_experiment,
    output logic [2:0] done_status,
    output wire [LANES-1:0] done_invalid,
    output wire [LANES-1:0] done_incomplete,
    output wire [LANES*COUNT_W-1:0] done_beats,
    output wire [LANES*COUNT_W-1:0] done_late
);
    localparam integer INDEX_W = DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam logic [2:0] SUCCESS=0, BAD_HEADER=1, INCOMPLETE=2, MALFORMED=3, TIME_OVERFLOW=4;
    typedef enum logic [2:0] {IDLE, CAPTURE, AWAIT_RELEASE, PLAY, REPORT} phase_t;
    phase_t phase;
    logic [LANES-1:0] members, complete, invalid, finished;
    logic [LANES*RUN_W-1:0] runs;
    logic [TIME_W-1:0] release_tick, prepare_deadline;
    logic [DELAY_W-1:0] last_delay [0:LANES-1];
    logic [COUNT_W-1:0] captured [0:LANES-1], transferred [0:LANES-1], late [0:LANES-1];
    wire [LANES-1:0] nonzero_runs, delay_out_of_range;
    wire [TIME_W:0] deadline_sum={1'b0,wall_tick}+{1'b0,s_prepare_ticks};
    wire good_header=s_members!=0 && (nonzero_runs & s_members)==s_members &&
                     s_prepare_ticks!=0 && !deadline_sum[TIME_W];
    wire [TIME_W:0] next_clock={1'b0,wall_tick}+(TIME_W+1)'(1);
    wire [TIME_W-1:0] age=wall_tick-launch_tick;
    wire preparing=phase==CAPTURE && wall_tick<prepare_deadline;
    wire collecting=!rst && preparing;
    wire playing=!rst && phase==PLAY;
    wire header_transfer=s_begin_valid && s_begin_ready;
    assign s_begin_ready=!rst && phase==IDLE;
    assign done_valid=!rst && phase==REPORT;
    assign done_incomplete=members & ~complete;
    assign done_invalid=members & invalid;

    for (genvar lane=0;lane<LANES;lane=lane+1) begin : g_lane
        logic [DATA_W-1:0] payload [0:DEPTH-1];
        logic [KEEP_W-1:0] keep [0:DEPTH-1];
        logic [DELAY_W-1:0] offsets [0:DEPTH-1];
        wire [DELAY_W-1:0] delay_i=i_delay[lane*DELAY_W+:DELAY_W];
        wire [KEEP_W-1:0] keep_i=i_keep[lane*KEEP_W+:KEEP_W];
        wire [RUN_W-1:0] run_i=i_run[lane*RUN_W+:RUN_W];
        wire [INDEX_W-1:0] write_at=INDEX_W'(captured[lane]);
        wire [INDEX_W-1:0] read_at=INDEX_W'(transferred[lane]);
        wire [COUNT_W-1:0] next_count=captured[lane]+1'b1;
        wire [TIME_W:0] end_clock=next_clock+(TIME_W+1)'(last_delay[lane]);
        wire last_in_storage=transferred[lane]+1'b1==captured[lane];
        wire first_expected=captured[lane]==0;
        wire keep_legal=keep_i!=0 && (keep_i & (keep_i+1'b1))==0 &&
                         (i_last[lane] || (&keep_i));
        wire beat_legal=run_i==runs[lane*RUN_W+:RUN_W] && keep_legal &&
                        i_first[lane]==first_expected &&
                        (first_expected ? delay_i==0 : delay_i>=last_delay[lane]) &&
                        (i_last[lane] || next_count!=COUNT_W'(DEPTH));
        assign nonzero_runs[lane]=s_runs[lane*RUN_W+:RUN_W]!=0;
        assign delay_out_of_range[lane]=end_clock[TIME_W];
        assign i_ready[lane]=collecting && members[lane] && !complete[lane];
        assign m_valid[lane]=playing && members[lane] && !finished[lane] &&
                             age>=TIME_W'(offsets[read_at]);
        assign m_first[lane]=transferred[lane]==0;
        assign m_last[lane]=last_in_storage;
        assign m_run[lane*RUN_W+:RUN_W]=runs[lane*RUN_W+:RUN_W];
        assign m_data[lane*DATA_W+:DATA_W]=payload[read_at];
        assign m_keep[lane*KEEP_W+:KEEP_W]=keep[read_at];
        assign m_delay[lane*DELAY_W+:DELAY_W]=offsets[read_at];
        assign done_beats[lane*COUNT_W+:COUNT_W]=transferred[lane];
        assign done_late[lane*COUNT_W+:COUNT_W]=late[lane];

        always_ff @(posedge clk) begin
            if (rst || header_transfer) begin
                {complete[lane],invalid[lane],finished[lane],captured[lane],transferred[lane],
                 late[lane],last_delay[lane]} <= '0;
            end else begin
                if (i_valid[lane] && i_ready[lane]) begin
                    if (i_last[lane])
                        complete[lane] <= 1;
                    if (!beat_legal)
                        invalid[lane] <= 1;
                    else if (!invalid[lane]) begin
                        {payload[write_at],keep[write_at],offsets[write_at]} <=
                            {i_data[lane*DATA_W+:DATA_W],keep_i,delay_i};
                        captured[lane] <= next_count;
                        last_delay[lane] <= delay_i;
                    end
                end
                if (m_valid[lane] && m_ready[lane]) begin
                    transferred[lane] <= transferred[lane]+1'b1;
                    if (age>TIME_W'(offsets[read_at]))
                        late[lane] <= late[lane]+1'b1;
                    if (last_in_storage)
                        finished[lane] <= 1;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {members,runs,release_tick,prepare_deadline,wall_tick,launch_tick,launched} <= '0;
            {done_experiment,done_status} <= '0;
        end else begin
            if (!(&wall_tick))
                wall_tick <= wall_tick+1'b1;
            launched <= 0;
            case (phase)
                IDLE: if (header_transfer) begin
                    members <= good_header ? s_members : '0;
                    {runs,release_tick,prepare_deadline} <= {s_runs,s_release,deadline_sum[TIME_W-1:0]};
                    done_experiment <= s_experiment;
                    launch_tick <= '0;
                    done_status <= good_header ? SUCCESS : BAD_HEADER;
                    if (good_header)
                        phase <= CAPTURE;
                    else
                        phase <= REPORT;
                end
                CAPTURE: if ((complete & members)==members) begin
                    if (|(invalid & members)) begin
                        done_status <= MALFORMED;
                        phase <= REPORT;
                    end else begin
                        phase <= AWAIT_RELEASE;
                    end
                end else if (!preparing) begin
                    done_status <= INCOMPLETE;
                    phase <= REPORT;
                end
                AWAIT_RELEASE: if (wall_tick>=release_tick) begin
                    if (next_clock[TIME_W] || |(delay_out_of_range & members)) begin
                        done_status <= TIME_OVERFLOW;
                        phase <= REPORT;
                    end else begin
                        {launched,launch_tick} <= {1'b1,next_clock[TIME_W-1:0]};
                        phase <= PLAY;
                    end
                end
                PLAY: if ((finished & members)==members)
                    phase <= REPORT;
                REPORT: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_COHORT
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if (launched) begin
                assert(launch_tick==wall_tick && m_valid==members && (m_first & members)==members);
                assert((complete & members)==members && !(|(invalid & members)));
            end
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_experiment,done_status,done_invalid,
                       done_incomplete,done_beats,done_late,launch_tick}));
            for (integer lane=0;lane<LANES;lane=lane+1) begin
                if ($past(m_valid[lane] && !m_ready[lane]))
                    assert(m_valid[lane] && $stable({m_first[lane],m_last[lane],
                        m_run[lane*RUN_W+:RUN_W],m_data[lane*DATA_W+:DATA_W],
                        m_keep[lane*KEEP_W+:KEEP_W],m_delay[lane*DELAY_W+:DELAY_W]}));
                assert(transferred[lane]<=captured[lane] && captured[lane]<=COUNT_W'(DEPTH));
                assert(late[lane]<=transferred[lane]);
            end
            cover(launched && (&members));
            cover(done_valid && done_status==MALFORMED);
            cover(done_valid && done_status==TIME_OVERFLOW);
        end
    end
`endif
endmodule

`default_nettype wire
