// ML-DSA engine: executes one op (see hwkey_defs.vh) at a time on the polynomial RAM,
// the byte RAM, the SHAKE core and the UART. Pulse `start` with the operands; `busy`
// drops when the op is done. All secrets live only in the two RAMs inside this module.
module mldsa_engine #(
    parameter RX_TIMEOUT = 100_000_000          // clocks between bytes before E_RX aborts
) (
    input  wire        clk,
    input  wire        start,
    input  wire [5:0]  op,
    input  wire [5:0]  d, a, b,
    input  wire [15:0] imm,
    input  wire [7:0]  len,
    output reg         busy  = 0,
    output reg         rej   = 0,               // sticky rejection flag (E_NORM / E_LOWCHK)
    input  wire        clr_rej,
    output reg         abort = 0,               // E_RX timed out

    input  wire [7:0]  rx_data,
    input  wire        rx_valid,
    output reg  [7:0]  tx_data  = 0,
    output reg         tx_start = 0,
    input  wire        tx_busy,

    input  wire [7:0]  rnd_data,
    input  wire        rnd_valid,

    output wire [15:0] key_id,                  // first two bytes of rho (public)

    output wire        flash_cs_n,              // configuration flash (SPI)
    output wire        flash_sck,
    output wire        flash_mosi,
    input  wire        flash_miso
);
    `include "hwkey_defs.vh"

    localparam [22:0] Q      = 23'd8380417;
    localparam [22:0] NINV   = 23'd8347681;    // 256^-1 mod q
    localparam [22:0] GAMMA1 = 23'd524288;
    localparam [22:0] HALFQ  = 23'd4190208;    // (q-1)/2
    localparam [22:0] Z_BOUND   = 23'd524092;  // gamma1 - beta
    localparam [22:0] LOW_BOUND = 23'd261692;  // gamma2 - beta
    localparam [22:0] GAMMA2    = 23'd261888;
    localparam [10:0] OMEGA     = 11'd55;

    // ------------------------------------------------------------ field helpers
    function [22:0] fadd(input [22:0] x, input [22:0] y);
        reg [23:0] s;
        begin s = x + y; fadd = (s >= Q) ? s - Q : s[22:0]; end
    endfunction
    function [22:0] fsub(input [22:0] x, input [22:0] y);
        fsub = (x >= y) ? x - y : x + Q - y;
    endfunction
    // number of multiples of 2*gamma2 (523776) that fit in v, 0..16
    function [4:0] dq(input [22:0] v);
        integer t;
        begin
            dq = 0;
            for (t = 1; t <= 16; t = t + 1)
                if (v >= t * 523776) dq = dq + 1'b1;
        end
    endfunction
    // Decompose (FIPS 204 Alg. 36), split in two pipeline steps.
    // remainder: v - m * 2*gamma2, in [0, 523776)  (523776 = 2^19 - 2^9)
    function [19:0] drem(input [22:0] v, input [4:0] m);
        drem = v - (({18'd0, m} << 19) - ({18'd0, m} << 9));
    endfunction
    // -> {r1[3:0], |r0|[19:0]}
    function [23:0] dfin(input [19:0] rr, input [4:0] m);
        reg [4:0]  r1;
        reg [19:0] ab;
        reg        neg;
        begin
            if (rr > 20'd261888) begin r1 = m + 1'b1; ab = 20'd523776 - rr; neg = 1; end
            else                 begin r1 = m;        ab = rr;               neg = 0; end
            if (r1 == 5'd16) begin r1 = 0; ab = neg ? ab + 1'b1 : 20'd1; end   // r0 - 1
            dfin = {r1[3:0], ab};
        end
    endfunction

    // ------------------------------------------------------------ memories
    reg  [13:0] pa_addr = 0, pb_addr = 0;
    reg         pa_we = 0, pb_we = 0;
    reg  [22:0] pa_din = 0, pb_din = 0;
    wire [22:0] pa_dout, pb_dout;
    poly_ram u_pram (
        .clk(clk),
        .addr_a(pa_addr), .we_a(pa_we), .din_a(pa_din), .dout_a(pa_dout),
        .addr_b(pb_addr), .we_b(pb_we), .din_b(pb_din), .dout_b(pb_dout));

    reg  [7:0] bmem [0:511];
    reg        bw_en = 0;
    reg  [8:0] bw_addr = 0;
    reg  [7:0] bw_data = 0;
    always @(posedge clk) if (bw_en) bmem[bw_addr] <= bw_data;

    reg  [15:0] rimm = 0;
    reg  [8:0]  cnt  = 0;
    wire [8:0]  br_addr = rimm[8:0] + cnt;
    wire [7:0]  br_data = bmem[br_addr];
    assign key_id = {bmem[B_RHO], bmem[B_RHO + 1]};

    // ------------------------------------------------------------ flash
    reg        f_cs_set = 0, f_cs_sel = 0, f_go = 0;
    reg  [7:0] f_din = 0;
    wire [7:0] f_dout;
    wire       f_busy;
    spi_flash u_flash (
        .clk(clk), .cs_set(f_cs_set), .cs_sel(f_cs_sel), .go(f_go), .din(f_din),
        .dout(f_dout), .busy(f_busy),
        .cs_n(flash_cs_n), .sck(flash_sck), .mosi(flash_mosi), .miso(flash_miso));
    wire f_rdy = !f_busy && !f_go && !f_cs_set;

    // ------------------------------------------------------------ SHAKE
    reg       sh_init = 0, sh_256 = 0, sh_abs = 0, sh_fin = 0, sh_next = 0;
    reg [7:0] sh_in = 0;
    wire [7:0] sh_out;
    wire       sh_ready;
    shake u_shake (
        .clk(clk), .init(sh_init), .shake256(sh_256), .absorb(sh_abs), .in_byte(sh_in),
        .finish(sh_fin), .next(sh_next), .out_byte(sh_out), .ready(sh_ready));
    // a command issued last clock hasn't reached `ready` yet
    wire sh_rdy = sh_ready && !(sh_init || sh_abs || sh_fin || sh_next);
    wire tx_rdy = !tx_busy && !tx_start;

    // ------------------------------------------------------------ multiplier, twiddles
    reg  [22:0] mm_a = 0, mm_b = 0;
    reg         mm_go = 0;
    wire [22:0] mm_r;
    wire        mm_v;
    modmul u_mul (.clk(clk), .a(mm_a), .b(mm_b), .in_valid(mm_go), .r(mm_r), .out_valid(mm_v));

    reg  [7:0]  k_n = 0;
    wire [22:0] zeta_k;
    zeta_rom u_zeta (.k(k_n), .w(zeta_k));

    // ------------------------------------------------------------ FSM
    localparam [6:0]
        S_IDLE = 0,  S_ZERO = 1,
        S_PW0  = 2,  S_PW1  = 3,  S_PW2  = 4,  S_PW3  = 5,
        S_NT0  = 6,  S_NT1  = 7,  S_NT2  = 8,  S_NT3  = 9,
        S_SC0  = 10, S_SC1  = 11, S_SC2  = 12, S_SC3  = 13,
        S_NM0  = 14, S_NM1  = 15, S_NM2  = 16, S_NM3  = 17, S_NM4 = 18,
        S_HINIT= 19, S_HABS = 20, S_HIMM = 21, S_HTRNG= 22, S_HFIN = 23, S_HSQ = 24,
        S_W0   = 25, S_W1   = 26, S_W2   = 27, S_W3   = 28, S_W4  = 29,
        S_REJA = 30, S_ETA0 = 31, S_ETA1 = 32, S_MASK = 33,
        S_BALL0= 34, S_BALL1= 35, S_BALL2= 36, S_BALL3= 37, S_BALL4 = 38,
        S_RX   = 39, S_TX   = 40, S_TXIMM= 41,
        S_TP0  = 42, S_TP1  = 43, S_TP2  = 44, S_TP3  = 45,
        S_NM5  = 46, S_NM6  = 47, S_W5   = 48, S_W6   = 49,
        S_REJA2= 50, S_ETA0B= 51, S_MASK2= 52,
        S_P2R0 = 53, S_P2R1 = 54, S_P2R2 = 55,
        S_H0   = 56, S_H1   = 57, S_H2   = 58, S_H3   = 59, S_H4  = 60, S_H5 = 61, S_H6 = 62, S_H7 = 63,
        S_BZERO= 64, S_K0   = 65, S_K1   = 66, S_K2   = 67, S_K3  = 68,
        S_FCS  = 69, S_FXI  = 70, S_FTX  = 71, S_FRX0 = 72, S_FRX1 = 73,
        S_FW0  = 74, S_FW1  = 75, S_FW2  = 76, S_FW3  = 77, S_BCMP = 78, S_FDONE = 79;

    reg [6:0]  st = S_IDLE;
    reg [10:0] hcnt = 0;                            // hints so far in this signature
    reg [5:0]  rop = 0, rd = 0, ra = 0, rb = 0;
    reg [7:0]  rlen = 0;
    reg [8:0]  idx = 0;
    reg [8:0]  len_n = 0, start_n = 0, j_n = 0;     // NTT loop counters
    reg [22:0] wq = 0, xa = 0, vtmp = 0, v0 = 0, v1 = 0;
    reg [4:0]  m0 = 0, m1 = 0;
    reg [27:0] acc = 0;
    reg [4:0]  nb = 0;
    reg [7:0]  b0 = 0, b1 = 0, jb = 0;
    reg [1:0]  bc = 0;
    reg [63:0] signs = 0;
    reg [31:0] word = 0;
    reg [26:0] tmo = 0;
    reg [7:0]  sq = 0;                              // registered squeeze byte
    reg [7:0]  rnd_hold = 0;
    reg        rnd_have = 0;

    // blocking temporaries
    reg [27:0] nacc;
    reg [5:0]  nnb;
    reg [22:0] tz, cen;
    reg [19:0] rr0 = 0, rr1 = 0;
    reg [23:0] dc0 = 0, dc1 = 0;

    wire [8:0]  bc_addr = {ra, 3'b000} + cnt;        // second operand of E_BCMP
    wire [7:0]  bc_data = bmem[bc_addr];
    wire is_ntt = (rop == E_NTT);
    wire [13:0] a_j  = {rd, j_n[7:0]};
    wire [13:0] a_jl = {rd, j_n[7:0] + len_n[7:0]};

    always @(posedge clk) begin
        pa_we <= 0; pb_we <= 0; bw_en <= 0; mm_go <= 0; tx_start <= 0;
        f_go <= 0; f_cs_set <= 0;
        sh_init <= 0; sh_abs <= 0; sh_fin <= 0; sh_next <= 0;
        if (clr_rej) rej <= 0;
        if (rnd_valid) begin rnd_hold <= rnd_data; rnd_have <= 1; end

        case (st)
        S_IDLE: if (start) begin
            rop <= op; rd <= d; ra <= a; rb <= b; rimm <= imm; rlen <= len;
            idx <= 0; cnt <= 0; busy <= 1; abort <= 0;
            case (op)
                E_ZERO:                       st <= S_ZERO;
                E_COPY, E_ADD, E_SUB,
                E_MUL, E_MAC:                 st <= S_PW0;
                E_NTT:  begin len_n <= 128; start_n <= 0; j_n <= 0; k_n <= 1;   st <= S_NT0; end
                E_INTT: begin len_n <= 1;   start_n <= 0; j_n <= 0; k_n <= 255; st <= S_NT0; end
                E_NORM, E_LOWCHK:             st <= S_NM0;
                E_HINIT:                      st <= S_HINIT;
                E_HABS:                       st <= S_HABS;
                E_HIMM, E_HIMMH:              st <= S_HIMM;
                E_HW1:                        st <= S_W0;
                E_HTRNG:                      st <= S_HTRNG;
                E_HFIN:                       st <= S_HFIN;
                E_HSQ:                        st <= S_HSQ;
                E_REJA: begin bc <= 0;        st <= S_REJA; end
                E_ETA:                        st <= S_ETA0;
                E_MASK: begin acc <= 0; nb <= 0; st <= S_MASK; end
                E_BALL:                       st <= S_BALL0;
                E_RX:   begin tmo <= 0;       st <= S_RX; end
                E_TX:                         st <= S_TX;
                E_TXIMM:                      st <= S_TXIMM;
                E_TXPOLY:                     st <= S_TP0;
                E_P2R:                        st <= S_P2R0;
                E_NORM2:                      st <= S_NM0;
                E_HINT: begin if (imm == 0) hcnt <= 0; st <= S_H0; end
                E_BZERO:                      st <= S_BZERO;
                E_TXPACK: begin acc <= 0; nb <= 0; st <= S_K0; end
                E_FCS:                        st <= S_FCS;
                E_FXI:                        st <= S_FXI;
                E_FTX:                        st <= S_FTX;
                E_FRX:                        st <= S_FRX0;
                E_FWAIT:                      st <= S_FW0;
                E_BCMP:                       st <= S_BCMP;
                default: busy <= 0;
            endcase
        end

        // ---------------- d = 0
        S_ZERO: begin
            pb_addr <= {rd, idx[7:0]}; pb_din <= 0; pb_we <= 1;
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end
        end

        // ---------------- pointwise: copy / add / sub / mul / mac
        S_PW0: begin pa_addr <= {ra, idx[7:0]}; pb_addr <= {rb, idx[7:0]}; st <= S_PW1; end
        S_PW1: st <= S_PW2;
        S_PW2: begin
            if (rop == E_MUL || rop == E_MAC) begin
                mm_a <= pa_dout; mm_b <= pb_dout; mm_go <= 1;
                pa_addr <= {rd, idx[7:0]};               // old d for MAC
                st <= S_PW3;
            end else begin
                pb_addr <= {rd, idx[7:0]}; pb_we <= 1;
                pb_din  <= (rop == E_COPY) ? pa_dout :
                           (rop == E_ADD)  ? fadd(pa_dout, pb_dout) : fsub(pa_dout, pb_dout);
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_PW0;
            end
        end
        S_PW3: if (mm_v) begin
            pb_addr <= {rd, idx[7:0]}; pb_we <= 1;
            pb_din  <= (rop == E_MAC) ? fadd(pa_dout, mm_r) : mm_r;
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_PW0;
        end

        // ---------------- NTT / inverse NTT (same loop order as ntt.rs)
        S_NT0: begin
            pa_addr <= a_j; pb_addr <= a_jl;
            wq <= is_ntt ? zeta_k : Q - zeta_k;
            st <= S_NT1;
        end
        S_NT1: st <= S_NT2;
        S_NT2: begin
            if (is_ntt) begin xa <= pa_dout; mm_a <= pb_dout; end
            else begin xa <= fadd(pa_dout, pb_dout); mm_a <= fsub(pa_dout, pb_dout); end
            mm_b <= wq; mm_go <= 1;
            st <= S_NT3;
        end
        S_NT3: if (mm_v) begin
            pa_addr <= a_j; pb_addr <= a_jl; pa_we <= 1; pb_we <= 1;
            pa_din  <= is_ntt ? fadd(xa, mm_r) : xa;
            pb_din  <= is_ntt ? fsub(xa, mm_r) : mm_r;
            st <= S_NT0;
            if (j_n + 1 == start_n + len_n) begin               // end of block
                k_n <= is_ntt ? k_n + 1'b1 : k_n - 1'b1;
                if (start_n + 2*len_n == 256) begin              // end of layer
                    start_n <= 0; j_n <= 0;
                    if (is_ntt ? (len_n == 1) : (len_n == 128)) begin
                        if (is_ntt) begin busy <= 0; st <= S_IDLE; end
                        else begin idx <= 0; st <= S_SC0; end
                    end else
                        len_n <= is_ntt ? len_n >> 1 : len_n << 1;
                end else begin
                    start_n <= start_n + 2*len_n;
                    j_n     <= start_n + 2*len_n;
                end
            end else
                j_n <= j_n + 1'b1;
        end
        // inverse NTT: multiply by 256^-1
        S_SC0: begin pa_addr <= {rd, idx[7:0]}; st <= S_SC1; end
        S_SC1: st <= S_SC2;
        S_SC2: begin mm_a <= pa_dout; mm_b <= NINV; mm_go <= 1; st <= S_SC3; end
        S_SC3: if (mm_v) begin
            pb_addr <= {rd, idx[7:0]}; pb_din <= mm_r; pb_we <= 1;
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_SC0;
        end

        // ---------------- rejection checks
        S_NM0: begin pa_addr <= {ra, idx[7:0]}; st <= S_NM1; end
        S_NM1: st <= S_NM2;
        S_NM2: begin vtmp <= pa_dout; st <= S_NM3; end
        S_NM3: begin m0  <= dq(vtmp);        st <= S_NM4; end
        S_NM4: begin rr0 <= drem(vtmp, m0);  st <= S_NM5; end
        S_NM5: begin dc0 <= dfin(rr0, m0);   st <= S_NM6; end
        S_NM6: begin
            cen = (vtmp > HALFQ) ? Q - vtmp : vtmp;
            if (rop == E_NORM || rop == E_NORM2) begin
                if (cen >= ((rop == E_NORM) ? Z_BOUND : GAMMA2)) rej <= 1;
            end else if (dc0[19:0] >= LOW_BOUND)
                rej <= 1;
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_NM0;
        end

        // ---------------- SHAKE plumbing
        S_HINIT: if (sh_rdy) begin
            sh_init <= 1; sh_256 <= rimm[0]; busy <= 0; st <= S_IDLE;
        end
        S_HABS: if (sh_rdy) begin
            sh_abs <= 1; sh_in <= br_data; cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
        end
        S_HIMM: if (sh_rdy) begin
            sh_abs <= 1; sh_in <= rimm[7:0]; busy <= 0; st <= S_IDLE;
        end
        S_HTRNG: if (sh_rdy && rnd_have) begin
            sh_abs <= 1; sh_in <= rnd_hold; rnd_have <= 0; cnt <= cnt + 1'b1;
            if ({1'b0, cnt} + 10'd1 == rimm[9:0]) begin busy <= 0; st <= S_IDLE; end
        end
        S_HFIN: if (sh_rdy) begin
            sh_fin <= 1; busy <= 0; st <= S_IDLE;
        end
        S_HSQ: if (sh_rdy) begin
            bw_en <= 1; bw_addr <= br_addr; bw_data <= sh_out; sh_next <= 1;
            cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
        end

        // ---------------- w1Encode: two 4-bit HighBits per byte
        S_W0: begin pa_addr <= {ra, idx[6:0], 1'b0}; pb_addr <= {ra, idx[6:0], 1'b1}; st <= S_W1; end
        S_W1: st <= S_W2;
        S_W2: begin v0 <= pa_dout; v1 <= pb_dout; st <= S_W3; end
        S_W3: begin m0  <= dq(v0);          m1  <= dq(v1);          st <= S_W4; end
        S_W4: begin rr0 <= drem(v0, m0);    rr1 <= drem(v1, m1);    st <= S_W5; end
        S_W5: begin dc0 <= dfin(rr0, m0);   dc1 <= dfin(rr1, m1);   st <= S_W6; end
        S_W6: if (sh_rdy) begin
            sh_abs <= 1; sh_in <= {dc1[23:20], dc0[23:20]};
            idx <= idx + 1'b1;
            if (idx == 127) begin busy <= 0; st <= S_IDLE; end else st <= S_W0;
        end

        // ---------------- RejNTTPoly: 3 bytes -> 23-bit candidate < q
        S_REJA: if (sh_rdy) begin sq <= sh_out; sh_next <= 1; st <= S_REJA2; end
        S_REJA2: begin
            st <= S_REJA;
            case (bc)
                2'd0: begin b0 <= sq; bc <= 1; end
                2'd1: begin b1 <= sq; bc <= 2; end
                default: begin
                    bc <= 0;
                    tz = {sq[6:0], b1, b0};
                    if (tz < Q) begin
                        pb_addr <= {rd, idx[7:0]}; pb_din <= tz; pb_we <= 1;
                        idx <= idx + 1'b1;
                        if (idx == 255) begin busy <= 0; st <= S_IDLE; end
                    end
                end
            endcase
        end

        // ---------------- RejBoundedPoly (eta = 4): nibble b < 9 -> 4 - b
        S_ETA0: if (sh_rdy) begin b0 <= sh_out; sh_next <= 1; st <= S_ETA0B; end
        S_ETA0B: begin
            st <= S_ETA1;
            if (b0[3:0] < 9) begin
                pb_addr <= {rd, idx[7:0]}; pb_we <= 1;
                pb_din  <= (b0[3:0] <= 4) ? 23'd4 - b0[3:0] : Q + 23'd4 - b0[3:0];
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end
            end
        end
        S_ETA1: begin
            st <= S_ETA0;
            if (b0[7:4] < 9) begin
                pb_addr <= {rd, idx[7:0]}; pb_we <= 1;
                pb_din  <= (b0[7:4] <= 4) ? 23'd4 - b0[7:4] : Q + 23'd4 - b0[7:4];
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end
            end
        end

        // ---------------- ExpandMask poly: 20-bit chunks b -> gamma1 - b
        S_MASK: if (sh_rdy) begin sq <= sh_out; sh_next <= 1; st <= S_MASK2; end
        S_MASK2: begin
            st <= S_MASK;
            nacc = acc | ({20'd0, sq} << nb);
            nnb  = nb + 8;
            if (nnb >= 20) begin
                pb_addr <= {rd, idx[7:0]}; pb_we <= 1;
                pb_din  <= (nacc[19:0] <= GAMMA1) ? GAMMA1 - nacc[19:0] : Q + GAMMA1 - nacc[19:0];
                acc <= nacc >> 20;
                nb  <= nnb - 20;
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end
            end else begin
                acc <= nacc;
                nb  <= nnb[4:0];
            end
        end

        // ---------------- SampleInBall (tau = 49), d must be zeroed first
        S_BALL0: if (sh_rdy) begin
            sh_next <= 1; signs <= {sh_out, signs[63:8]}; cnt <= cnt + 1'b1;
            if (cnt == 7) begin idx <= 207; st <= S_BALL1; end
        end
        S_BALL1: if (sh_rdy) begin
            sh_next <= 1;
            if ({1'b0, sh_out} <= idx) begin
                jb <= sh_out; pa_addr <= {rd, sh_out}; st <= S_BALL2;
            end
        end
        S_BALL2: st <= S_BALL3;
        S_BALL3: begin                                   // c[i] = c[j]
            pb_addr <= {rd, idx[7:0]}; pb_din <= pa_dout; pb_we <= 1; st <= S_BALL4;
        end
        S_BALL4: begin                                   // c[j] = +-1
            pa_addr <= {rd, jb}; pa_din <= signs[0] ? Q - 1'b1 : 23'd1; pa_we <= 1;
            signs <= signs >> 1;
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_BALL1;
        end

        // ---------------- UART
        S_RX: begin
            if (rx_valid) begin
                bw_en <= 1; bw_addr <= br_addr; bw_data <= rx_data;
                tmo <= 0; cnt <= cnt + 1'b1;
                if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
            end else if (tmo == RX_TIMEOUT) begin
                abort <= 1; busy <= 0; st <= S_IDLE;
            end else
                tmo <= tmo + 1'b1;
        end
        S_TX: if (tx_rdy) begin
            tx_data <= br_data; tx_start <= 1; cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
        end
        S_TXIMM: if (tx_rdy) begin
            tx_data <= rimm[7:0]; tx_start <= 1; busy <= 0; st <= S_IDLE;
        end
        S_TP0: begin pa_addr <= {ra, idx[7:0]}; st <= S_TP1; end
        S_TP1: st <= S_TP2;
        S_TP2: begin word <= {9'd0, pa_dout}; bc <= 0; st <= S_TP3; end
        S_TP3: if (tx_rdy) begin
            tx_data <= word[7:0]; tx_start <= 1; word <= word >> 8; bc <= bc + 1'b1;
            if (bc == 3) begin
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_TP0;
            end
        end

        // ---------------- Power2Round: t = t1 * 2^13 + t0, t0 in (-4096, 4096]
        S_P2R0: begin pa_addr <= {rd, idx[7:0]}; st <= S_P2R1; end
        S_P2R1: st <= S_P2R2;
        S_P2R2: begin
            pa_addr <= {rd, idx[7:0]}; pa_we <= 1;
            pb_addr <= {rb, idx[7:0]}; pb_we <= 1;
            if (pa_dout[12:0] > 13'd4096) begin
                pa_din <= pa_dout[22:13] + 1'b1;
                pb_din <= Q + pa_dout[12:0] - 23'd8192;
            end else begin
                pa_din <= pa_dout[22:13];
                pb_din <= pa_dout[12:0];
            end
            idx <= idx + 1'b1;
            if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_P2R0;
        end

        // ---------------- MakeHint: h = HighBits(a) != HighBits(b), positions -> B_HINT
        S_H0: begin pa_addr <= {ra, idx[7:0]}; pb_addr <= {rb, idx[7:0]}; st <= S_H1; end
        S_H1: st <= S_H2;
        S_H2: begin v0  <= pa_dout;         v1  <= pb_dout;         st <= S_H3; end
        S_H3: begin m0  <= dq(v0);          m1  <= dq(v1);          st <= S_H4; end
        S_H4: begin rr0 <= drem(v0, m0);    rr1 <= drem(v1, m1);    st <= S_H5; end
        S_H5: begin dc0 <= dfin(rr0, m0);   dc1 <= dfin(rr1, m1);   st <= S_H6; end
        S_H6: begin
            if (dc0[23:20] != dc1[23:20]) begin
                if (hcnt < OMEGA) begin bw_en <= 1; bw_addr <= B_HINT + hcnt[8:0]; bw_data <= idx[7:0]; end
                hcnt <= hcnt + 1'b1;
            end
            idx <= idx + 1'b1;
            st <= (idx == 255) ? S_H7 : S_H0;
        end
        S_H7: begin                                        // running count for this poly
            if (hcnt > OMEGA) rej <= 1;
            else begin bw_en <= 1; bw_addr <= B_HINT + OMEGA[8:0] + rimm[8:0]; bw_data <= hcnt[7:0]; end
            busy <= 0; st <= S_IDLE;
        end

        S_BZERO: begin
            bw_en <= 1; bw_addr <= br_addr; bw_data <= 0; cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
        end

        // ---------------- bit-packed send (LSB first): t1 (10 bits) or gamma1 - z (20 bits)
        S_K0: begin pa_addr <= {ra, idx[7:0]}; st <= S_K1; end
        S_K1: st <= S_K2;
        S_K2: begin
            tz = fsub(GAMMA1, pa_dout);
            if (rimm[0]) begin acc <= acc | ({8'd0, tz[19:0]} << nb); nb <= nb + 5'd20; end
            else         begin acc <= acc | ({18'd0, pa_dout[9:0]} << nb);           nb <= nb + 5'd10; end
            st <= S_K3;
        end
        S_K3: begin
            if (nb >= 8) begin
                if (tx_rdy) begin tx_data <= acc[7:0]; tx_start <= 1; acc <= acc >> 8; nb <= nb - 5'd8; end
            end else begin
                idx <= idx + 1'b1;
                if (idx == 255) begin busy <= 0; st <= S_IDLE; end else st <= S_K0;
            end
        end

        // ---------------- flash
        S_FCS: if (f_rdy) begin f_cs_set <= 1; f_cs_sel <= rimm[0]; st <= S_FDONE; end
        S_FXI: if (f_rdy) begin f_go <= 1; f_din <= rimm[7:0];      st <= S_FDONE; end
        S_FDONE: if (f_rdy) begin busy <= 0; st <= S_IDLE; end
        S_FTX: if (f_rdy) begin
            f_go <= 1; f_din <= br_data; cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) st <= S_FDONE;
        end
        S_FRX0: if (f_rdy) begin f_go <= 1; f_din <= 8'h00; st <= S_FRX1; end
        S_FRX1: if (f_rdy) begin
            bw_en <= 1; bw_addr <= br_addr; bw_data <= f_dout; cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end else st <= S_FRX0;
        end
        // read status register (05) until WIP = 0
        S_FW0: if (f_rdy) begin f_cs_set <= 1; f_cs_sel <= 1; st <= S_FW1; end
        S_FW1: if (f_rdy) begin f_go <= 1; f_din <= 8'h05; st <= S_FW2; end
        S_FW2: if (f_rdy) begin f_go <= 1; f_din <= 8'h00; st <= S_FW3; end
        S_FW3: if (f_rdy) begin
            if (f_dout[0]) begin f_go <= 1; f_din <= 8'h00; end
            else begin f_cs_set <= 1; f_cs_sel <= 0; st <= S_FDONE; end
        end
        S_BCMP: begin
            if (br_data != bc_data) rej <= 1;
            cnt <= cnt + 1'b1;
            if (cnt == rlen - 1) begin busy <= 0; st <= S_IDLE; end
        end

        default: st <= S_IDLE;
        endcase
    end
endmodule
