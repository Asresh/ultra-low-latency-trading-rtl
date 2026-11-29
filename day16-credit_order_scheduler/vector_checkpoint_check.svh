    localparam integer RECEIPT_W=ID_W+3+2*SLOTS+LANES+2+DESC_W+BYTE_W+SUM_D_W+SUM_B_W+32;
    wire [RECEIPT_W-1:0] receipt_word={done_id,done_status,done_live,done_bad_rows,done_bad_lanes,done_bad_port,
                                       done_native_d,done_native_b,done_sum_d,done_sum_b,done_crc32};
    integer checked_rows=0,checked_receipts=0;

    task automatic arm(input integer id,input logic expect_pause);
        @(negedge clk);
        {cp_valid,cp_id}={1'b1,ID_W'(id)};
        @(posedge clk);
        if(!cp_ready || checkpoint_paused!==expect_pause)
            $fatal(1,"checkpoint request %0d eligibility or pause differs",id);
        @(negedge clk);
        cp_valid=0;
    endtask

    task automatic take_row(input integer id,slot,stall,input logic [ROW_W-1:0] expected);
        while(!image_valid) @(negedge clk);
        for(integer remaining=stall;remaining>=0;remaining--) begin
            if(!image_valid || checkpoint_paused ||
               {image_id,image_slot,image_row,image_last}!=={ID_W'(id),SLOT_W'(slot),expected,(slot==SLOTS-1)})
                $fatal(1,"bad checkpoint %0d row %0d, actual %h expected %h",id,slot,image_row,expected);
            if(remaining!=0) @(negedge clk);
        end
        image_ready=1;
        @(negedge clk);
        image_ready=0;
        checked_rows++;
    endtask

    task automatic take_receipt(input logic [RECEIPT_W-1:0] expected,input integer stall);
        while(!done_valid) @(negedge clk);
        for(integer remaining=stall;remaining>=0;remaining--) begin
            if(!done_valid || image_valid || checkpoint_paused || receipt_word!==expected)
                $fatal(1,"checkpoint terminal mismatch actual %h expected %h",receipt_word,expected);
            if(remaining!=0) @(negedge clk);
        end
        done_ready=1;
        @(negedge clk);
        done_ready=0;
        checked_receipts++;
    endtask
