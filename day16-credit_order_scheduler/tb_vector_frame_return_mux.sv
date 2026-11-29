`timescale 1ns/1ps
`default_nettype none

module tb_vector_frame_return_mux #(
    parameter integer PATHS=3,
    localparam integer PATH_W=$clog2(PATHS+1)
);
    reg clk=0;
    always #5 clk=~clk;
    reg rst=1;
    reg [PATHS-1:0] s_valid;
    wire [PATHS-1:0] s_ready;
    reg [PATHS*12-1:0] s_requests;
    wire r_valid;
    reg r_ready;
    wire [PATH_W-1:0] r_path;
    wire [11:0] r_request;
    reg a_valid;
    wire a_ready;
    reg [PATH_W-1:0] a_path;
    reg [15:0] a_reply;
    wire [PATHS-1:0] m_valid;
    reg [PATHS-1:0] m_ready;
    wire [15:0] m_reply;
    wire m_address_fault;

    vector_frame_return_mux #(.PATHS(PATHS),.REQUEST_W(12),.REPLY_W(16)) dut (.*);

    integer fd,fields,cycle=0,handoffs=0,faults=0;
    reg er_valid,ea_ready,efault;
    reg [PATH_W-1:0] er_path;
    reg [11:0] er_request;
    reg [PATHS-1:0] e_source_ready,e_sink_valid;
    string file_path;

    initial begin
        if (!$value$plusargs("vectors=%s",file_path))
            $fatal(1,"+vectors is required");
        fd=$fopen(file_path,"r");
        if (!fd) $fatal(1,"could not open %s",file_path);
        while (!$feof(fd)) begin
            @(negedge clk);
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,s_valid,s_requests,r_ready,a_valid,a_path,a_reply,m_ready,
                er_valid,er_path,er_request,e_source_ready,ea_ready,e_sink_valid,efault);
            if (fields==15) begin
                #1;
                if (!rst) begin
                    if ({r_valid,s_ready,a_ready,m_valid,m_address_fault}!==
                        {er_valid,e_source_ready,ea_ready,e_sink_valid,efault})
                        $fatal(1,"mux cycle %0d status or owner mismatch",cycle);
                    if (r_valid && {r_path,r_request}!=={er_path,er_request})
                        $fatal(1,"mux cycle %0d selected wrong physical request",cycle);
                    if ((|m_valid) && m_reply!==a_reply)
                        $fatal(1,"mux cycle %0d reply payload changed",cycle);
                    handoffs+=int'(a_valid && a_ready);
                    faults+=int'(a_valid && a_ready && m_address_fault);
                end
                cycle+=1;
            end else if (!$feof(fd))
                $fatal(1,"malformed mux tape at cycle %0d",cycle);
        end
        $fclose(fd);
        if (!handoffs || !faults)
            $fatal(1,"no mux ownership activity");
        $display("PASS frame return mux paths=%0d cycles=%0d replies=%0d faults=%0d",PATHS,cycle,handoffs,faults);
        $finish;
    end
endmodule

`default_nettype wire
