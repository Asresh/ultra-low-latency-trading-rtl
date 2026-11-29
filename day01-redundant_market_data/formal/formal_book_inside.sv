`timescale 1ns/1ps
`default_nettype none

// Check a padded tree against independent selection and aggregation passes.
module formal_book_inside (
    input wire best_is_high,
    input wire [2:0] eligible,
    input wire [95:0] prices, shares
);
    wire [31:0] price;
    wire [33:0] total;
    wire [1:0] count;
    mold_book_inside #(.ORDERS(3)) dut (.*);

    logic [31:0] expected_price;
    logic [33:0] expected_total;
    logic [1:0] expected_count;
    always @* begin
        expected_price = best_is_high ? 32'd0 : '1;
        for (integer pos = 0; pos < 3; pos++) begin
            if (eligible[pos] && (best_is_high ? prices[32*pos+:32] > expected_price :
                                               prices[32*pos+:32] < expected_price))
                expected_price = prices[32*pos+:32];
        end
        if (eligible == 0)
            expected_price = 0;
        expected_total = 0;
        expected_count = 0;
        for (integer pos = 0; pos < 3; pos++) begin
            if (eligible[pos] && prices[32*pos+:32] == expected_price) begin
                expected_total += 34'(shares[32*pos+:32]);
                expected_count += 1'b1;
            end
        end
        assert({price,total,count} == {expected_price,expected_total,expected_count});
    end
endmodule

`default_nettype wire
