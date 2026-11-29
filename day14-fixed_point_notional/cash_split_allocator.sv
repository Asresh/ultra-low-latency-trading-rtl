`timescale 1ns/1ps
`default_nettype none

// Allocate one signed integer amount across ordered beneficiary weights.
// Floors of the magnitudes are augmented by descending exact remainders.
module cash_split_allocator #(
    parameter integer ROWS = 8,
    parameter integer AMOUNT_W = 65,
    parameter integer WEIGHT_W = 16,
    parameter integer BENEFICIARY_W = 16,
    localparam integer COUNT_W = $clog2(ROWS+1),
    localparam integer DEN_W = WEIGHT_W+COUNT_W
) (
    input wire clk,
    input wire rst,
    input wire begin_valid,
    output wire begin_ready,
    input wire [15:0] begin_tag,
    input wire [COUNT_W-1:0] begin_rows,
    input wire signed [AMOUNT_W-1:0] begin_amount,

    input wire row_valid,
    output wire row_ready,
    input wire [15:0] row_tag,
    input wire [BENEFICIARY_W-1:0] row_beneficiary,
    input wire [WEIGHT_W-1:0] row_weight,
    input wire row_last,
    input wire abort_valid,
    output wire abort_ready,

    output wire m_valid,
    input wire m_ready,
    output wire [15:0] m_tag,
    output wire [COUNT_W-1:0] m_index,
    output wire [BENEFICIARY_W-1:0] m_beneficiary,
    output wire [WEIGHT_W-1:0] m_weight,
    output wire signed [AMOUNT_W-1:0] m_allocation,
    output wire [DEN_W-1:0] m_remainder,
    output wire m_rounding_unit,
    output wire m_last,

    output wire done_valid,
    input wire done_ready,
    output wire [15:0] done_tag,
    output logic [2:0] done_status,
    output logic [COUNT_W-1:0] done_rows,
    output logic [COUNT_W-1:0] done_rounding_units,
    output logic signed [AMOUNT_W-1:0] done_total
);
    localparam integer INDEX_W = ROWS>1 ? $clog2(ROWS) : 1;
    localparam integer PRODUCT_W = AMOUNT_W+WEIGHT_W;
    localparam logic [2:0] SUCCESS=0, BAD_COUNT=1, BAD_TAG=2, BAD_BENEFICIARY=3,
                           BAD_WEIGHT=4, BAD_LAST=5, ABORTED=6;
    typedef enum logic [2:0] {
        IDLE, LOAD, DIVIDE_START, DIVIDE_WAIT, ASSIGN_UNIT, EMIT, DONE
    } phase_t;
    phase_t phase;

    logic [15:0] tag;
    logic negative;
    logic [AMOUNT_W-1:0] magnitude;
    logic [COUNT_W-1:0] row_count,loaded,extra_left;
    logic [INDEX_W-1:0] index;
    logic [DEN_W-1:0] denominator;
    logic [AMOUNT_W-1:0] sum_floors;
    logic [ROWS-1:0] rounded;
    logic [BENEFICIARY_W-1:0] beneficiaries [0:ROWS-1];
    logic [WEIGHT_W-1:0] weights [0:ROWS-1];
    logic [AMOUNT_W-1:0] floors [0:ROWS-1];
    logic [DEN_W-1:0] remainders [0:ROWS-1];

    wire [INDEX_W-1:0] load_index = INDEX_W'(loaded);
    wire [COUNT_W-1:0] next_loaded = loaded+1'b1;
    wire last_truth = next_loaded==row_count;
    wire [PRODUCT_W-1:0] numerator = magnitude*weights[index];
    wire [PRODUCT_W-1:0] quotient;
    wire [WEIGHT_W-1:0] unused_upper_quotient = quotient[PRODUCT_W-1:AMOUNT_W];
    wire [DEN_W-1:0] remainder;
    wire divide_ready,divide_valid;
    wire [AMOUNT_W-1:0] new_total = sum_floors + AMOUNT_W'(quotient);
    wire [AMOUNT_W-1:0] residual = magnitude-new_total;
    wire [AMOUNT_W-1:0] unsigned_allocation = floors[index]+AMOUNT_W'(rounded[index]);
    logic duplicate, candidate_found;
    logic [DEN_W-1:0] best_remainder;
    logic [INDEX_W-1:0] best_index;

    assign begin_ready = !rst && phase==IDLE;
    assign abort_ready = !rst && phase==LOAD;
    assign row_ready = abort_ready && !abort_valid;
    assign m_valid = !rst && phase==EMIT;
    assign m_tag = tag;
    assign m_index = COUNT_W'(index);
    assign m_beneficiary = beneficiaries[index];
    assign m_weight = weights[index];
    assign m_allocation = negative ? -$signed(unsigned_allocation) : $signed(unsigned_allocation);
    assign m_remainder = remainders[index];
    assign m_rounding_unit = rounded[index];
    assign m_last = COUNT_W'(index)+1'b1==row_count;
    assign done_valid = !rst && phase==DONE;
    assign done_tag = tag;

    cash_variable_divider #(.NUM_W(PRODUCT_W),.DEN_W(DEN_W)) divider (
        .clk,.rst,.s_valid(phase==DIVIDE_START),.s_ready(divide_ready),
        .s_number(numerator),.s_divisor(denominator),.m_valid(divide_valid),
        .m_ready(phase==DIVIDE_WAIT),.m_whole(quotient),.m_remainder(remainder)
    );

    always @* begin
        duplicate = 0;
        candidate_found = 0;
        best_remainder = '0;
        best_index = '0;
        for (integer row=0;row<ROWS;row=row+1) begin
            if (row<int'(loaded) && beneficiaries[row]==row_beneficiary)
                duplicate = 1;
            if (row<int'(row_count) && !rounded[row] &&
                (!candidate_found || remainders[row]>best_remainder)) begin
                candidate_found = 1;
                best_remainder = remainders[row];
                best_index = INDEX_W'(row);
            end
        end
    end

    task automatic fail(input logic [2:0] status);
        begin
            done_status <= status;
            phase <= DONE;
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {tag,negative,magnitude,row_count,loaded,extra_left,index,denominator,sum_floors,rounded} <= '0;
            {done_status,done_rows,done_rounding_units,done_total} <= '0;
        end else begin
            case (phase)
                IDLE: if (begin_valid) begin
                    {tag,row_count,negative} <= {begin_tag,begin_rows,begin_amount[AMOUNT_W-1]};
                    magnitude <= begin_amount[AMOUNT_W-1] ? $unsigned(-begin_amount) : $unsigned(begin_amount);
                    {loaded,extra_left,index,denominator,sum_floors,rounded} <= '0;
                    {done_rows,done_rounding_units,done_total} <= '0;
                    done_status <= SUCCESS;
                    if (begin_rows==0 || int'(begin_rows)>ROWS)
                        fail(BAD_COUNT);
                    else
                        phase <= LOAD;
                end
                LOAD: if (abort_valid) begin
                    fail(ABORTED);
                end else if (row_valid) begin
                    if (row_tag!=tag)
                        fail(BAD_TAG);
                    else if (row_beneficiary==0 || duplicate)
                        fail(BAD_BENEFICIARY);
                    else if (row_weight==0)
                        fail(BAD_WEIGHT);
                    else if (row_last!=last_truth)
                        fail(BAD_LAST);
                    else begin
                        {beneficiaries[load_index],weights[load_index]} <= {row_beneficiary,row_weight};
                        denominator <= denominator+DEN_W'(row_weight);
                        loaded <= next_loaded;
                        if (last_truth)
                            phase <= DIVIDE_START;
                    end
                end
                DIVIDE_START: if (divide_ready)
                    phase <= DIVIDE_WAIT;
                DIVIDE_WAIT: if (divide_valid) begin
                    {floors[index],remainders[index]} <= {AMOUNT_W'(quotient),remainder};
                    sum_floors <= new_total;
                    if (m_last) begin
                        index <= '0;
                        extra_left <= COUNT_W'(residual);
                        done_rounding_units <= COUNT_W'(residual);
                        if (residual!=0)
                            phase <= ASSIGN_UNIT;
                        else
                            phase <= EMIT;
                    end else begin
                        index <= index+1'b1;
                        phase <= DIVIDE_START;
                    end
                end
                ASSIGN_UNIT: begin
                    rounded[best_index] <= 1;
                    extra_left <= extra_left-1'b1;
                    if (extra_left==1)
                        phase <= EMIT;
                end
                EMIT: if (m_ready) begin
                    done_rows <= done_rows+1'b1;
                    done_total <= done_total+m_allocation;
                    if (m_last)
                        phase <= DONE;
                    else
                        index <= index+1'b1;
                end
                DONE: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_CASH_SPLIT
    logic initialized = 0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_tag,m_index,m_beneficiary,m_weight,m_allocation,
                                           m_remainder,m_rounding_unit,m_last}));
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_tag,done_status,done_rows,done_rounding_units,done_total}));
            if (phase==DIVIDE_START)
                assert(denominator!=0 && loaded==row_count);
            if (phase==DIVIDE_WAIT && divide_valid) begin
                assert(quotient<=PRODUCT_W'(magnitude) && remainder<denominator);
                assert({1'b0,new_total}<={1'b0,magnitude});
                if (m_last)
                    assert(residual<AMOUNT_W'(row_count));
            end
            if (phase==ASSIGN_UNIT)
                assert(candidate_found && extra_left!=0);
            if (m_valid)
                assert(m_beneficiary!=0 && m_weight!=0 && m_remainder<denominator);
            if (done_valid && done_status==SUCCESS) begin
                assert(done_rows==row_count && done_rounding_units<row_count);
                assert(done_total==(negative ? -$signed(magnitude) : $signed(magnitude)));
            end
            cover(m_valid && m_rounding_unit && m_allocation<0);
            cover(done_valid && done_status==SUCCESS && done_rows==2 && done_rounding_units!=0);
            cover(done_valid && done_status==ABORTED);
        end
    end
`endif
endmodule

`default_nettype wire
