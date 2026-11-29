`ifndef POSITION_BASIS_FIELDS_SVH
`define POSITION_BASIS_FIELDS_SVH

`define PB_OPEN    3'd0
`define PB_FILL    3'd1
`define PB_MARK    3'd2
`define PB_READ    3'd3
`define PB_SEAL    3'd4
`define PB_RESTORE 3'd5

`define PB_OK          4'd0
`define PB_BAD_SLOT    4'd1
`define PB_BAD_OP      4'd2
`define PB_BAD_FIELDS  4'd3
`define PB_EPOCH       4'd4
`define PB_INACTIVE    4'd5
`define PB_BUSY        4'd6
`define PB_SEQUENCE    4'd7
`define PB_EXHAUSTED   4'd8
`define PB_CHECKPOINT  4'd9
`define PB_POSITION    4'd10
`define PB_PNL         4'd11
`define PB_UPSTREAM    4'd12

// Short flag, held shares and cost, anchor shares and cost, allocation
// remainder, signed cumulative gross realized P&L, signed cumulative fees.
`define PB_STATE_W(POS,BASIS,PNL) (1+3*(POS)+2*(BASIS)+2*(PNL))

`endif
