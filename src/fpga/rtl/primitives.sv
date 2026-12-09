// REVIEW: CRYPTO (shake, modmul) and PLUMBING (poly_ram). Building blocks of the engine:
//   shake      SHAKE128 / SHAKE256 (Keccak-f[1600], one round per clock)
//   modmul     a * b mod q, 7-stage pipeline
//   poly_ram   64 polynomials x 256 coefficients, dual port

// SHAKE128 / SHAKE256 sponge, one byte in or out per command, one Keccak round per clock.
//   init     clear the state and pick the rate (shake256 ? 136 : 168 bytes)
//   absorb   XOR in_byte into the state
//   finish   pad (0x1F ... 0x80) and permute; out_byte is then the first output byte
//   next     move to the next output byte
// Issue a command only while `ready` is high, at most one per clock.
module shake (
    input  logic       clk,
    input  logic       init,
    input  logic       shake256,
    input  logic       absorb,
    input  logic [7:0] in_byte,
    input  logic       finish,
    input  logic       next,
    output logic [7:0] out_byte,
    output logic       ready
);
    logic [1599:0] st    = 0;     // lane (x, y) is st[64*(x + 5y) +: 64]
    logic [7:0]    pos   = 0;     // byte position in the rate part
    logic [7:0]    rate  = 136;
    logic          busy  = 0;
    logic [4:0]    round = 0;

    assign ready    = !busy;
    assign out_byte = st[8 * pos +: 8];

    function automatic logic [63:0] rol(logic [63:0] v, int n);
        return (n == 0) ? v : ((v << n) | (v >> (64 - n)));
    endfunction

    // rho rotation offsets, indexed by x*5 + y
    function automatic int rho_offset(int x, int y);
        case (x * 5 + y)
            0:  return 0;
            1:  return 36;
            2:  return 3;
            3:  return 41;
            4:  return 18;
            5:  return 1;
            6:  return 44;
            7:  return 10;
            8:  return 45;
            9:  return 2;
            10: return 62;
            11: return 6;
            12: return 43;
            13: return 15;
            14: return 61;
            15: return 28;
            16: return 55;
            17: return 25;
            18: return 21;
            19: return 56;
            20: return 27;
            21: return 20;
            22: return 39;
            23: return 8;
            24: return 14;
            default: return 0;
        endcase
    endfunction

    // iota round constants
    function automatic logic [63:0] round_constant(logic [4:0] i);
        case (i)
            0:  return 64'h0000000000000001;
            1:  return 64'h0000000000008082;
            2:  return 64'h800000000000808A;
            3:  return 64'h8000000080008000;
            4:  return 64'h000000000000808B;
            5:  return 64'h0000000080000001;
            6:  return 64'h8000000080008081;
            7:  return 64'h8000000000008009;
            8:  return 64'h000000000000008A;
            9:  return 64'h0000000000000088;
            10: return 64'h0000000080008009;
            11: return 64'h000000008000000A;
            12: return 64'h000000008000808B;
            13: return 64'h800000000000008B;
            14: return 64'h8000000000008089;
            15: return 64'h8000000000008003;
            16: return 64'h8000000000008002;
            17: return 64'h8000000000000080;
            18: return 64'h000000000000800A;
            19: return 64'h800000008000000A;
            20: return 64'h8000000080008081;
            21: return 64'h8000000000008080;
            22: return 64'h0000000080000001;
            23: return 64'h8000000080008008;
            default: return 64'h0;
        endcase
    endfunction

    // One Keccak-f[1600] round: theta, rho, pi, chi, iota.
    function automatic logic [1599:0] keccak_round(logic [1599:0] s, logic [63:0] rc);
        logic [1599:0] a;
        logic [1599:0] b;
        logic [319:0]  c;
        logic [319:0]  d;
        a = s;
        // theta
        for (int x = 0; x < 5; x++) begin
            c[64*x +: 64] = a[64*x +: 64] ^ a[64*(x+5) +: 64] ^ a[64*(x+10) +: 64]
                          ^ a[64*(x+15) +: 64] ^ a[64*(x+20) +: 64];
        end
        for (int x = 0; x < 5; x++) begin
            d[64*x +: 64] = c[64*((x+4)%5) +: 64] ^ rol(c[64*((x+1)%5) +: 64], 1);
        end
        for (int x = 0; x < 5; x++) begin
            for (int y = 0; y < 5; y++) begin
                a[64*(x+5*y) +: 64] = a[64*(x+5*y) +: 64] ^ d[64*x +: 64];
            end
        end
        // rho and pi
        for (int x = 0; x < 5; x++) begin
            for (int y = 0; y < 5; y++) begin
                b[64*(y + 5*((2*x + 3*y) % 5)) +: 64] = rol(a[64*(x+5*y) +: 64], rho_offset(x, y));
            end
        end
        // chi
        for (int x = 0; x < 5; x++) begin
            for (int y = 0; y < 5; y++) begin
                a[64*(x+5*y) +: 64] = b[64*(x+5*y) +: 64]
                                    ^ (~b[64*((x+1)%5 + 5*y) +: 64] & b[64*((x+2)%5 + 5*y) +: 64]);
            end
        end
        // iota
        a[63:0] = a[63:0] ^ rc;
        return a;
    endfunction

    logic [1599:0] padded;

    always_ff @(posedge clk) begin
        if (busy) begin
            // permutation in progress: 24 rounds
            st    <= keccak_round(st, round_constant(round));
            round <= round + 1'b1;
            if (round == 5'd23) begin
                busy <= 0;
            end
        end else if (init) begin
            st   <= 0;
            pos  <= 0;
            rate <= shake256 ? 8'd136 : 8'd168;
        end else if (absorb) begin
            st[8*pos +: 8] <= st[8*pos +: 8] ^ in_byte;
            if (pos == rate - 1) begin
                pos   <= 0;
                busy  <= 1;
                round <= 0;
            end else begin
                pos <= pos + 1'b1;
            end
        end else if (finish) begin
            padded = st;
            padded[8*pos +: 8]      = padded[8*pos +: 8] ^ 8'h1F;
            padded[8*(rate-1) +: 8] = padded[8*(rate-1) +: 8] ^ 8'h80;
            st    <= padded;
            pos   <= 0;
            busy  <= 1;
            round <= 0;
        end else if (next) begin
            if (pos == rate - 1) begin
                pos   <= 0;
                busy  <= 1;
                round <= 0;
            end else begin
                pos <= pos + 1'b1;
            end
        end
    end
endmodule

// r = a * b mod q with q = 2^23 - 2^13 + 1. Pipelined: out_valid follows in_valid by
// 7 clocks. The reduction uses 2^23 = 2^13 - 1 (mod q): the high part is folded down three
// times, then one conditional subtraction.
module modmul (
    input  logic        clk,
    input  logic [22:0] a,
    input  logic [22:0] b,
    input  logic        in_valid,
    output logic [22:0] r         = 0,
    output logic        out_valid = 0
);
    localparam logic [23:0] Q = 24'd8380417;

    logic [22:0] a1 = 0;
    logic [22:0] b1 = 0;
    logic [45:0] p  = 0;
    logic [45:0] p2 = 0;
    logic [36:0] x1 = 0;
    logic [27:0] x2 = 0;
    logic [23:0] x3 = 0;
    logic [5:0]  v  = 0;

    always_ff @(posedge clk) begin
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

// 64 slots x 256 coefficients x 23 bits, true dual port, 1 clock read latency.
// Address = {slot[5:0], index[7:0]}.
module poly_ram (
    input  logic        clk,

    input  logic [13:0] addr_a,
    input  logic        we_a,
    input  logic [22:0] din_a,
    output logic [22:0] dout_a,

    input  logic [13:0] addr_b,
    input  logic        we_b,
    input  logic [22:0] din_b,
    output logic [22:0] dout_b
);
    (* ram_style = "block" *) logic [22:0] mem [16384];

    // Plain `always` (not always_ff): both ports write the same array, which is how a
    // true dual-port block RAM is described.
    always @(posedge clk) begin
        if (we_a) begin
            mem[addr_a] <= din_a;
        end
        dout_a <= mem[addr_a];
    end

    always @(posedge clk) begin
        if (we_b) begin
            mem[addr_b] <= din_b;
        end
        dout_b <= mem[addr_b];
    end
endmodule
