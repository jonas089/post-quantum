// r = a*b mod q, q = 2^23 - 2^13 + 1. Pipelined, `out_valid` follows `in_valid` by 7 clocks.
// Reduction uses 2^23 = 2^13 - 1 (mod q): fold the high part down three times, then one
// conditional subtract.
module modmul (
    input  wire        clk,
    input  wire [22:0] a,
    input  wire [22:0] b,
    input  wire        in_valid,
    output reg  [22:0] r = 0,
    output reg         out_valid = 0
);
    localparam [23:0] Q = 24'd8380417;

    reg [22:0] a1 = 0, b1 = 0;
    reg [45:0] p = 0, p2 = 0;
    reg [36:0] x1 = 0;
    reg [27:0] x2 = 0;
    reg [23:0] x3 = 0;
    reg [5:0]  v = 0;

    always @(posedge clk) begin
        a1 <= a;
        b1 <= b;
        p  <= a1 * b1;
        p2 <= p;
        x1 <= p2[22:0] + ({14'd0, p2[45:23]} << 13) - p2[45:23];
        x2 <= x1[22:0] + ({14'd0, x1[36:23]} << 13) - x1[36:23];
        x3 <= x2[22:0] + ({19'd0, x2[27:23]} << 13) - x2[27:23];
        r  <= (x3 >= Q) ? x3 - Q : x3[22:0];
        {out_valid, v} <= {v, in_valid};
    end
endmodule
