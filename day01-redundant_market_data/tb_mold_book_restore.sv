`timescale 1ns/1ps
`default_nettype none

module tb_mold_book_restore;
    localparam integer SLOTS = 3, ORDERS = 3, EPOCH_W = 4;
    localparam logic [127:0] KEY = 128'h000000000042000f000000000000002a;
    localparam logic [127:0] VALUE = 128'h00000000000000000000003c00000078;
    // zlib CRC over the canonical little-endian pair.
    localparam logic [31:0] CRC = 32'h42340763;
    logic clk = 0, rst = 1;
    always #5 clk = !clk;
    logic publish_enable = 1, prior_seeded = 0;
    logic [3:0] prior_epoch = 0, restore_epoch = 0;
    logic restore_valid = 0, prepared_ready = 0;
    wire restore_ready, prepared_valid, prepared_ok;
    logic [1:0] restore_kind = 0, restore_slot = 0;
    logic [31:0] restore_id = 0, restore_crc = 0;
    logic [63:0] restore_sequence = 0;
    logic [2:0] restore_count = 0, restore_index = 0;
    logic [127:0] restore_word = 0;
    wire [31:0] prepared_id, unexpected_restore;
    wire stage_active, stage_clear, stage_write, stage_publish;
    wire [2:0] stage_error;
    wire [1:0] stage_slot, stage_size, stage_index;
    wire [3:0] stage_epoch;
    wire [63:0] stage_sequence;
    wire [151:0] stage_order;

    integer clears = 0, stores = 0, commits = 0;
    mold_book_restore #(.SLOTS(SLOTS), .ORDERS(ORDERS), .EPOCH_W(EPOCH_W)) dut (.*);

    always @(posedge clk) begin
        if (stage_clear)
            clears <= clears + 1;
        if (stage_write) begin
            stores <= stores + 1;
            if ({stage_slot,stage_epoch,stage_sequence,stage_index,stage_order} !==
                {2'd1,4'd5,64'd110,2'd0,64'd42,16'd15,8'h42,32'd120,32'd60})
                $fatal(1,"private write data differs from canonical image");
        end
        if (stage_publish) begin
            commits <= commits + 1;
            if (stage_size != 1 || stage_slot != 1 || stage_epoch != 5 || stage_sequence != 110)
                $fatal(1,"wrong staged generation published");
        end
    end

    task automatic step;
        @(posedge clk);
        @(negedge clk);
    endtask

    task automatic send(input logic [1:0] kind, input logic [2:0] row,
                        input logic [127:0] payload);
        restore_kind = kind;
        restore_index = row;
        restore_word = payload;
        restore_valid = 1;
        do @(posedge clk); while (!restore_ready);
        @(negedge clk);
        restore_valid = 0;
    endtask

    task automatic open_image(input logic [31:0] id, checksum);
        restore_id = id;
        restore_slot = 1;
        restore_epoch = 5;
        restore_sequence = 110;
        restore_count = 2;
        restore_crc = checksum;
        send(0, 0, 0);
    endtask

    task automatic check_prepared(input logic [31:0] id, input logic [2:0] error,
                                  input integer stall);
        repeat (stall) begin
            if (!prepared_valid || prepared_id != id || prepared_ok != (error == 0) ||
                stage_error != error || restore_ready)
                $fatal(1,"prepared payload differs while waiting");
            step();
        end
        prepared_ready = 1;
        step();
        prepared_ready = 0;
    endtask

    initial begin
        repeat (2) step();
        rst = 0;
        open_image(1, CRC ^ 1);
        send(1, 0, KEY);
        send(1, 1, VALUE);
        check_prepared(1, 5, 4);
        send(2, 0, 0);
        if (stage_active || commits || stores)
            $fatal(1,"bad CRC could publish or write the corrupt value");

        open_image(2, CRC);
        restore_sequence = 111;
        send(1, 0, KEY);
        restore_sequence = 110;
        send(1, 1, VALUE);
        check_prepared(2, 2, 2);
        send(3, 0, 0);
        if (stage_active || commits || stores || unexpected_restore != 1)
            $fatal(1,"corrupt row metadata was not rejected and counted");

        prior_seeded = 1;
        prior_epoch = 5;
        open_image(3, CRC);
        send(1, 0, KEY);
        send(1, 1, VALUE);
        check_prepared(3, 1, 2);
        send(3, 0, 0);
        if (stage_active || clears != 2)
            $fatal(1,"older epoch touched private state");
        prior_epoch = 4;

        open_image(4, CRC);
        send(1, 0, KEY);
        rst = 1;
        step();
        rst = 0;
        if (stage_active || prepared_valid || unexpected_restore != 0)
            $fatal(1,"reset did not flush the partial stage");
        open_image(5, CRC);
        send(1, 0, KEY);
        send(1, 1, VALUE);
        check_prepared(5, 0, 3);
        restore_id = 6;
        send(2, 0, 0);
        if (!stage_active || commits || stores != 1 || unexpected_restore != 1)
            $fatal(1,"foreign publish changed ownership");

        restore_id = 5;
        publish_enable = 0;
        restore_kind = 2;
        restore_valid = 1;
        repeat (6) begin
            @(posedge clk);
            if (restore_ready || !stage_active || commits)
                $fatal(1,"publication ignored the held gate");
            @(negedge clk);
        end
        publish_enable = 1;
        step();
        restore_valid = 0;
        if (stage_active || commits != 1 || stores != 1)
            $fatal(1,"matching terminal did not publish exactly once");
        $display("PASS stage receiver: CRC, metadata, epochs, reset, prepare hold and exact publish ownership");
        $finish;
    end
endmodule

`default_nettype wire
