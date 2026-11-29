    function automatic logic [31:0] crc_row(input logic [31:0] previous, input logic [127:0] row);
        logic [31:0] update;
        begin
            update = previous;
            for (integer lane = 0; lane < 16; lane++) begin
                update = update ^ {24'd0,row[8*lane+:8]};
                for (integer bit_index = 0; bit_index < 8; bit_index++)
                    update = (update >> 1) ^ (update[0] ? 32'hedb88320 : 32'd0);
            end
            crc_row = update;
        end
    endfunction
