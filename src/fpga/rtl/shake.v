// SHAKE128 / SHAKE256 sponge, one byte in or out per command, one Keccak round per clock.
//   init     : clear state, pick rate (shake256 ? 136 : 168)
//   absorb   : XOR in_byte into the state
//   finish   : pad (0x1F ... 0x80) and permute; out_byte is then the first output byte
//   next     : move to the next output byte
// Issue a command only while `ready` is high, at most one per clock.
module shake (
    input  wire       clk,
    input  wire       init,
    input  wire       shake256,
    input  wire       absorb,
    input  wire [7:0] in_byte,
    input  wire       finish,
    input  wire       next,
    output wire [7:0] out_byte,
    output wire       ready
);
    reg [1599:0] st    = 0;
    reg [7:0]    pos   = 0;
    reg [7:0]    rate  = 136;
    reg          busy  = 0;
    reg [4:0]    round = 0;

    assign ready    = !busy;
    assign out_byte = st[8*pos +: 8];

    function [63:0] rol(input [63:0] v, input integer n);
        rol = (n == 0) ? v : ((v << n) | (v >> (64 - n)));
    endfunction

    function integer rho_ofs(input integer x, input integer y);
        case (x*5 + y)
            0: rho_ofs = 0;   1: rho_ofs = 36;  2: rho_ofs = 3;   3: rho_ofs = 41;  4: rho_ofs = 18;
            5: rho_ofs = 1;   6: rho_ofs = 44;  7: rho_ofs = 10;  8: rho_ofs = 45;  9: rho_ofs = 2;
           10: rho_ofs = 62; 11: rho_ofs = 6;  12: rho_ofs = 43; 13: rho_ofs = 15; 14: rho_ofs = 61;
           15: rho_ofs = 28; 16: rho_ofs = 55; 17: rho_ofs = 25; 18: rho_ofs = 21; 19: rho_ofs = 56;
           20: rho_ofs = 27; 21: rho_ofs = 20; 22: rho_ofs = 39; 23: rho_ofs = 8;  24: rho_ofs = 14;
           default: rho_ofs = 0;
        endcase
    endfunction

    function [63:0] rc(input [4:0] i);
        case (i)
            0:  rc = 64'h0000000000000001;  1: rc = 64'h0000000000008082;
            2:  rc = 64'h800000000000808A;  3: rc = 64'h8000000080008000;
            4:  rc = 64'h000000000000808B;  5: rc = 64'h0000000080000001;
            6:  rc = 64'h8000000080008081;  7: rc = 64'h8000000000008009;
            8:  rc = 64'h000000000000008A;  9: rc = 64'h0000000000000088;
            10: rc = 64'h0000000080008009; 11: rc = 64'h000000008000000A;
            12: rc = 64'h000000008000808B; 13: rc = 64'h800000000000008B;
            14: rc = 64'h8000000000008089; 15: rc = 64'h8000000000008003;
            16: rc = 64'h8000000000008002; 17: rc = 64'h8000000000000080;
            18: rc = 64'h000000000000800A; 19: rc = 64'h800000008000000A;
            20: rc = 64'h8000000080008081; 21: rc = 64'h8000000000008080;
            22: rc = 64'h0000000080000001; 23: rc = 64'h8000000080008008;
            default: rc = 64'h0;
        endcase
    endfunction

    // One Keccak-f[1600] round. Lane (x,y) is s[64*(x+5y) +: 64].
    function [1599:0] keccak_round(input [1599:0] s, input [63:0] k);
        reg [1599:0] a, b;
        reg [319:0]  c, d;
        integer x, y;
        begin
            a = s;
            for (x = 0; x < 5; x = x + 1)
                c[64*x +: 64] = a[64*x +: 64] ^ a[64*(x+5) +: 64] ^ a[64*(x+10) +: 64]
                              ^ a[64*(x+15) +: 64] ^ a[64*(x+20) +: 64];
            for (x = 0; x < 5; x = x + 1)
                d[64*x +: 64] = c[64*((x+4)%5) +: 64] ^ rol(c[64*((x+1)%5) +: 64], 1);
            for (x = 0; x < 5; x = x + 1)
                for (y = 0; y < 5; y = y + 1)
                    a[64*(x+5*y) +: 64] = a[64*(x+5*y) +: 64] ^ d[64*x +: 64];
            for (x = 0; x < 5; x = x + 1)                 // rho + pi
                for (y = 0; y < 5; y = y + 1)
                    b[64*(y + 5*((2*x+3*y)%5)) +: 64] = rol(a[64*(x+5*y) +: 64], rho_ofs(x, y));
            for (x = 0; x < 5; x = x + 1)                 // chi
                for (y = 0; y < 5; y = y + 1)
                    a[64*(x+5*y) +: 64] = b[64*(x+5*y) +: 64]
                        ^ (~b[64*((x+1)%5 + 5*y) +: 64] & b[64*((x+2)%5 + 5*y) +: 64]);
            a[63:0] = a[63:0] ^ k;                         // iota
            keccak_round = a;
        end
    endfunction

    reg [1599:0] padded;
    always @(posedge clk) begin
        if (busy) begin
            st    <= keccak_round(st, rc(round));
            round <= round + 1'b1;
            if (round == 5'd23) busy <= 1'b0;
        end else if (init) begin
            st   <= 0;
            pos  <= 0;
            rate <= shake256 ? 8'd136 : 8'd168;
        end else if (absorb) begin
            st[8*pos +: 8] <= st[8*pos +: 8] ^ in_byte;
            if (pos == rate - 1) begin pos <= 0; busy <= 1'b1; round <= 0; end
            else pos <= pos + 1'b1;
        end else if (finish) begin
            padded = st;
            padded[8*pos +: 8]        = padded[8*pos +: 8] ^ 8'h1F;
            padded[8*(rate-1) +: 8]   = padded[8*(rate-1) +: 8] ^ 8'h80;
            st    <= padded;
            pos   <= 0;
            busy  <= 1'b1;
            round <= 0;
        end else if (next) begin
            if (pos == rate - 1) begin pos <= 0; busy <= 1'b1; round <= 0; end
            else pos <= pos + 1'b1;
        end
    end
endmodule
