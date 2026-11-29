`ifndef MARKET_LIQUIDITY_FIELDS_SVH
`define MARKET_LIQUIDITY_FIELDS_SVH

// Native leg, from MSB to LSB: valid, side, price, old/new depth,
// old/new order count, gross displayed removal/addition.
`define ML_LEG_W(PRICE,DEPTH,ID,QTY) (2+(PRICE)+2*(DEPTH)+2*(ID)+2*(QTY))

`define ML_NONE        3'd0
`define ML_OPEN        3'd1
`define ML_REPLENISHED 3'd2
`define ML_EXPIRED     3'd3
`define ML_OVERFLOW    3'd4
`define ML_EPISODE_W(SEQ,DEPTH,VOLUME,AGE) (3+2*(SEQ)+2*(DEPTH)+6*(VOLUME)+(AGE))

`define ML_QUERY_W(BANK,RUN,EPOCH,GEN,TAG,PRICE,SEQ,DEPTH,ID,RECORD) \
    (3+(BANK)+(RUN)+(EPOCH)+(GEN)+(TAG)+2+(PRICE)+(SEQ)+(DEPTH)+(ID)+(RECORD))

`endif
