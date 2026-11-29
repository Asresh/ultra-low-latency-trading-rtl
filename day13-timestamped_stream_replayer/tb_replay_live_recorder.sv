`timescale 1ns/1ps
`default_nettype none

module tb_replay_live_recorder #(
    parameter integer DEPTH=9,
    localparam integer GEN_W=3,
    localparam integer LOSS_W=3,
    localparam integer COUNT_W=$clog2(DEPTH+1),
    localparam integer DRIVE_W=1+1+1+3+1+GEN_W+16+16+16+64+1+64+64+16+8+1+1+1,
    localparam integer RESPONSE_W=16+1+3+2+GEN_W+COUNT_W+3*LOSS_W+32,
    localparam integer IMAGE_W=1+GEN_W+1+1+128
);
    reg clk=0;
    always #5 clk=~clk;
    reg rst=1;

    reg ctrl_valid;
    wire ctrl_ready;
    reg [2:0] ctrl_op;
    reg ctrl_bank;
    reg [GEN_W-1:0] ctrl_generation;
    reg [15:0] ctrl_tag,ctrl_filter,ctrl_mask;
    reg [63:0] ctrl_origin;

    wire response_valid;
    reg response_ready;
    wire [15:0] response_tag;
    wire response_bank;
    wire [2:0] response_status;
    wire [1:0] response_state;
    wire [GEN_W-1:0] response_generation;
    wire [COUNT_W-1:0] response_records;
    wire [LOSS_W-1:0] response_dropped,response_filtered,response_unframed;
    wire [31:0] response_crc;

    reg sample_valid;
    reg [63:0] sample_tick,sample_data;
    reg [15:0] sample_tag;
    reg [7:0] sample_keep;
    reg sample_first,sample_last;

    wire image_valid;
    reg image_ready;
    wire image_bank;
    wire [GEN_W-1:0] image_generation;
    wire [127:0] image_data;
    wire image_first,image_last;

    wire [RESPONSE_W-1:0] response={response_tag,response_bank,response_status,response_state,
        response_generation,response_records,response_dropped,response_filtered,response_unframed,response_crc};
    wire [IMAGE_W-1:0] image={image_bank,image_generation,image_first,image_last,image_data};
    wire [2:0] control={ctrl_ready,response_valid,image_valid};

    replay_live_recorder #(.DEPTH(DEPTH),.GEN_W(GEN_W),.LOSS_W(LOSS_W)) dut (.*);

    reg [DRIVE_W-1:0] drive;
    reg [2:0] expected_control;
    reg [RESPONSE_W-1:0] expected_response;
    reg [IMAGE_W-1:0] expected_image;

    string vec,capture,wave;
    integer fd,archive,fields,edges=0,images=0,words=0,reports=0,holds=0;

    initial begin
        if (!$value$plusargs("vectors=%s",vec) || !$value$plusargs("capture=%s",capture))
            $fatal(1,"+vectors and +capture are required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_replay_live_recorder);
        end
        fd=$fopen(vec,"r");
        archive=$fopen(capture,"w");
        if (!(fd && archive))
            $fatal(1,"recorder fixture paths unavailable");
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h %h\n",drive,expected_control,expected_response,expected_image);
            if (fields==4) begin
                @(negedge clk);
                {rst,ctrl_valid,response_ready,ctrl_op,ctrl_bank,ctrl_generation,ctrl_tag,
                 ctrl_filter,ctrl_mask,ctrl_origin,sample_valid,sample_tick,sample_data,
                 sample_tag,sample_keep,sample_first,sample_last,image_ready}=drive;
                #1;
                if (!rst) begin
                    if (control!==expected_control)
                        $fatal(1,"edge=%0d control expected %x got %x",edges,expected_control,control);
                    if (response_valid && response!==expected_response)
                        $fatal(1,"edge=%0d response code=%0d state=%0d count=%0d: %x != %x",
                            edges,response_status,response_state,response_records,response,expected_response);
                    if (image_valid && image!==expected_image)
                        $fatal(1,"edge=%0d output bank=%0d actual %x expected %x",edges,image_bank,image,expected_image);
                    if (image_valid && image_ready) begin
                        $fwrite(archive,"%h %h %032h\n",image_first,image_last,image_data);
                        images+=int'(image_last);
                        words+=1;
                    end
                    holds+=int'(image_valid && !image_ready);
                    reports+=int'(response_valid && response_ready);
                end
                edges+=1;
                @(posedge clk);
            end else if (!$feof(fd))
                $fatal(1,"broken vector line at edge %0d",edges);
        end
        $fclose(fd);
        $fclose(archive);
        if (!images || !words || !reports || !holds)
            $fatal(1,"missing exercised recorder channels");
        $display("PASS live recorder depth=%0d clocks=%0d reports=%0d images=%0d data=%0d held=%0d",
            DEPTH,edges,reports,images,words,holds);
        $finish;
    end
endmodule

`default_nettype wire
