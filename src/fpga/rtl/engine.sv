// REVIEW: CRYPTO (the polynomial, hash and sampler instructions) and PLUMBING (UART, flash,
// byte copies). Executes one instruction (op_t in isa.sv) at a time: pulse `start` with the
// operands, and `busy` drops when the instruction is done.
//
// The engine owns the polynomial RAM (64 slots x 256 coefficients), the byte RAM (512 bytes),
// the SHAKE core, the multiplier and the UART / flash byte streams. All key material lives
// only in the two RAMs.
//
// Polynomial RAM reads take 2 clocks (address, then data), so most instructions are a
// "read -> wait -> use" sequence of states, repeated for idx = 0 .. 255.
module engine
    import mldsa_math::*;
    import isa::*;
#(
    parameter int RX_TIMEOUT = 100_000_000  // clocks between host bytes before RX gives up
) (
    input  logic        clk,

    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  d,              // polynomial slots
    input  logic [5:0]  a,
    input  logic [5:0]  b,
    input  logic [15:0] imm,
    input  logic [7:0]  len,
    output logic        busy  = 0,
    output logic        rej   = 0,      // sticky reject flag (CHK_*, MAKEHINT, BYTES_CMP)
    input  logic        clr_rej,
    output logic        abort = 0,      // RX timed out

    input  logic [7:0]  rx_data,
    input  logic        rx_valid,
    output logic [7:0]  tx_data  = 0,
    output logic        tx_start = 0,
    input  logic        tx_busy,

    input  logic [7:0]  rnd_data,
    input  logic        rnd_valid,

    output logic [15:0] key_id,         // first two bytes of rho (public)

    output logic        flash_cs_n,
    output logic        flash_sck,
    output logic        flash_mosi,
    input  logic        flash_miso
);

    op_t         rop  = P_ZERO;
    logic [5:0]  rd   = 0;
    logic [5:0]  ra   = 0;
    logic [5:0]  rb   = 0;
    logic [15:0] rimm = 0;
    logic [7:0]  rlen = 0;
    logic [8:0]  idx  = 0;  // coefficient index
    logic [8:0]  cnt  = 0;  // byte index

    logic [13:0] pa_addr = 0;  // {slot, index}
    logic [13:0] pb_addr = 0;
    logic        pa_we   = 0;
    logic        pb_we   = 0;
    coeff_t      pa_din  = 0;
    coeff_t      pb_din  = 0;
    coeff_t      pa_dout;
    coeff_t      pb_dout;

    poly_ram u_pram (
        .clk,
        .addr_a (pa_addr),
        .we_a   (pa_we),
        .din_a  (pa_din),
        .dout_a (pa_dout),
        .addr_b (pb_addr),
        .we_b   (pb_we),
        .din_b  (pb_din),
        .dout_b (pb_dout)
    );

    logic [7:0] bmem [512];
    logic       bw_en   = 0;
    logic [8:0] bw_addr = 0;
    logic [7:0] bw_data = 0;

    always_ff @(posedge clk) begin
        if (bw_en) begin
            bmem[bw_addr] <= bw_data;
        end
    end

    // Read ports: bytes[imm + cnt], and bytes[8*d + cnt] for BYTES_CMP.
    logic [8:0] br_addr;
    logic [7:0] br_data;
    logic [8:0] bc_addr;
    logic [7:0] bc_data;
    assign br_addr = rimm[8:0] + cnt;
    assign br_data = bmem[br_addr];
    assign bc_addr = {rd, 3'b000} + cnt;
    assign bc_data = bmem[bc_addr];

    assign key_id = {bmem[B_RHO], bmem[B_RHO + 1]};

    logic       sh_init = 0;
    logic       sh_256  = 0;
    logic       sh_abs  = 0;
    logic       sh_fin  = 0;
    logic       sh_next = 0;
    logic [7:0] sh_in   = 0;
    logic [7:0] sh_out;
    logic       sh_ready;

    shake u_shake (
        .clk,
        .init     (sh_init),
        .shake256 (sh_256),
        .absorb   (sh_abs),
        .in_byte  (sh_in),
        .finish   (sh_fin),
        .next     (sh_next),
        .out_byte (sh_out),
        .ready    (sh_ready)
    );

    // Ready for a new command. A command pulsed in the last clock hasn't reached `ready` yet.
    logic sh_rdy;
    assign sh_rdy = sh_ready && !(sh_init || sh_abs || sh_fin || sh_next);

    logic tx_rdy;
    assign tx_rdy = !tx_busy && !tx_start;

    logic       f_cs_set = 0;
    logic       f_cs_sel = 0;
    logic       f_go     = 0;
    logic [7:0] f_din    = 0;
    logic [7:0] f_dout;
    logic       f_busy;

    spi_flash u_flash (
        .clk,
        .cs_set (f_cs_set),
        .cs_sel (f_cs_sel),
        .go     (f_go),
        .din    (f_din),
        .dout   (f_dout),
        .busy   (f_busy),
        .cs_n   (flash_cs_n),
        .sck    (flash_sck),
        .mosi   (flash_mosi),
        .miso   (flash_miso)
    );

    logic f_rdy;
    assign f_rdy = !f_busy && !f_go && !f_cs_set;

    coeff_t mm_a  = 0;
    coeff_t mm_b  = 0;
    logic   mm_go = 0;
    coeff_t mm_r;
    logic   mm_v;

    modmul u_mul (
        .clk,
        .a         (mm_a),
        .b         (mm_b),
        .in_valid  (mm_go),
        .r         (mm_r),
        .out_valid (mm_v)
    );

    coeff_t zetas [256];
    initial begin
        for (int k = 0; k < 256; k++) begin
            zetas[k] = zeta(k);
        end
    end

    logic [7:0] k_n = 0;
    coeff_t     zeta_k;
    assign zeta_k = zetas[k_n];

    typedef enum logic [6:0] {
        IDLE,
        ZERO,
        // coefficient-wise ops
        PW_READ, PW_WAIT, PW_OP, PW_MUL,
        // NTT and inverse NTT
        NTT_READ, NTT_WAIT, NTT_BFLY, NTT_WRITE,
        SCALE_READ, SCALE_WAIT, SCALE_MUL, SCALE_WRITE,
        // ops built on Decompose
        DEC_READ, DEC_WAIT, DEC_LOAD, DEC_QUOT, DEC_REM, DEC_FINAL, DEC_USE, HINT_COUNT,
        // Power2Round
        P2R_READ, P2R_WAIT, P2R_WRITE,
        // SHAKE
        HASH_INIT, HASH_ABSORB, HASH_BYTE, HASH_NONCE_HI, HASH_TRNG, HASH_FINISH, HASH_SQUEEZE,
        // samplers
        REJA_GET, REJA_USE,
        ETA_GET, ETA_USE,
        MASK_GET, MASK_USE,
        BALL_SIGNS, BALL_GET, BALL_WAIT, BALL_MOVE, BALL_SET,
        // UART
        UART_RX, UART_TX, UART_BYTE,
        PACK_READ, PACK_WAIT, PACK_LOAD, PACK_SEND,
        // flash
        FL_SELECT_S, FL_BYTE_S, FL_WRITE_S, FL_READ_GO, FL_READ_STORE,
        FL_POLL_SELECT, FL_POLL_CMD, FL_POLL_GO, FL_POLL_CHECK, FL_DONE,
        // byte memory
        BYTES_ZERO_S, BYTES_CMP_S
    } state_t;

    state_t st = IDLE;

    // NTT loop counters (same loop order as ntt.rs)
    logic [8:0]  len_n   = 0;
    logic [8:0]  start_n = 0;
    logic [8:0]  j_n     = 0;
    coeff_t      wq      = 0;   // twiddle of the current butterfly
    coeff_t      xa      = 0;   // butterfly input kept while the multiplier runs

    // Decompose pipeline, two coefficients side by side
    coeff_t      v0  = 0;
    coeff_t      v1  = 0;
    logic [4:0]  m0  = 0;
    logic [4:0]  m1  = 0;
    logic [19:0] rr0 = 0;
    logic [19:0] rr1 = 0;
    decomp_t     dc0 = 0;
    decomp_t     dc1 = 0;
    logic [10:0] hcnt = 0;      // hints so far in this signature

    // samplers and packing
    logic [27:0] acc   = 0;     // bit buffer
    logic [4:0]  nb    = 0;     // number of bits in acc
    logic [7:0]  sq    = 0;     // squeezed byte
    logic [7:0]  b0    = 0;
    logic [7:0]  b1    = 0;
    logic [7:0]  jb    = 0;
    logic [1:0]  bc    = 0;     // byte count within a RejNTTPoly candidate
    logic        half  = 0;     // which nibble (RejBoundedPoly)
    logic [63:0] signs = 0;     // SampleInBall sign bits

    // UART and TRNG
    logic [26:0] tmo      = 0;
    logic [7:0]  rnd_hold = 0;
    logic        rnd_have = 0;

    logic is_ntt;
    assign is_ntt = (rop == P_NTT);

    logic [13:0] addr_j;        // NTT butterfly addresses: {slot, j} and {slot, j + len}
    logic [13:0] addr_jl;
    assign addr_j  = {rd, j_n[7:0]};
    assign addr_jl = {rd, j_n[7:0] + len_n[7:0]};

    // blocking temporaries (used only inside one state)
    coeff_t      tz;
    logic [27:0] nacc;
    logic [5:0]  nnb;
    logic [3:0]  nib;

    // ---- helpers for the state machine

    // The instruction is finished.
    task automatic done();
        busy <= 0;
        st   <= IDLE;
    endtask

    // Next coefficient: continue in state `again`, or finish after index `last`.
    task automatic next_coeff(state_t again, logic [8:0] last = 255);
        idx <= idx + 1'b1;
        if (idx == last) begin
            done();
        end else begin
            st <= again;
        end
    endtask

    // Next byte: finish after `len` bytes.
    task automatic next_byte();
        cnt <= cnt + 1'b1;
        if (cnt == rlen - 1) begin
            done();
        end
    endtask

    // d[idx] = v
    task automatic write_coeff(coeff_t v);
        pb_addr <= {rd, idx[7:0]};
        pb_din  <= v;
        pb_we   <= 1;
    endtask

    always_ff @(posedge clk) begin
        // one-clock pulses
        pa_we    <= 0;
        pb_we    <= 0;
        bw_en    <= 0;
        mm_go    <= 0;
        tx_start <= 0;
        sh_init  <= 0;
        sh_abs   <= 0;
        sh_fin   <= 0;
        sh_next  <= 0;
        f_go     <= 0;
        f_cs_set <= 0;

        if (clr_rej) begin
            rej <= 0;
        end
        if (rnd_valid) begin
            rnd_hold <= rnd_data;
            rnd_have <= 1;
        end

        case (st)

            IDLE: begin
                if (start) begin
                    rop   <= op;
                    rd    <= d;
                    ra    <= a;
                    rb    <= b;
                    rimm  <= imm;
                    rlen  <= len;
                    idx   <= 0;
                    cnt   <= 0;
                    busy  <= 1;
                    abort <= 0;
                    case (op)
                        P_ZERO:        st <= ZERO;
                        P_COPY:        st <= PW_READ;
                        P_ADD:         st <= PW_READ;
                        P_SUB:         st <= PW_READ;
                        P_MUL:         st <= PW_READ;
                        P_MAC:         st <= PW_READ;
                        P_NTT: begin
                            len_n   <= 128;
                            start_n <= 0;
                            j_n     <= 0;
                            k_n     <= 1;
                            st      <= NTT_READ;
                        end
                        P_INTT: begin
                            len_n   <= 1;
                            start_n <= 0;
                            j_n     <= 0;
                            k_n     <= 255;
                            st      <= NTT_READ;
                        end
                        P_POWER2ROUND: st <= P2R_READ;
                        P_MAKEHINT: begin
                            if (imm == 0) begin
                                hcnt <= 0;      // first polynomial of a signature
                            end
                            st <= DEC_READ;
                        end
                        CHK_Z:         st <= DEC_READ;
                        CHK_LOW:       st <= DEC_READ;
                        CHK_CT0:       st <= DEC_READ;
                        H_W1:          st <= DEC_READ;
                        H_INIT:        st <= HASH_INIT;
                        H_ABSORB:      st <= HASH_ABSORB;
                        H_BYTE:        st <= HASH_BYTE;
                        H_NONCE:       st <= HASH_BYTE;
                        H_TRNG:        st <= HASH_TRNG;
                        H_FINISH:      st <= HASH_FINISH;
                        H_SQUEEZE:     st <= HASH_SQUEEZE;
                        SAMPLE_A: begin
                            bc <= 0;
                            st <= REJA_GET;
                        end
                        SAMPLE_ETA:    st <= ETA_GET;
                        SAMPLE_MASK: begin
                            acc <= 0;
                            nb  <= 0;
                            st  <= MASK_GET;
                        end
                        SAMPLE_BALL:   st <= BALL_SIGNS;
                        RX: begin
                            tmo <= 0;
                            st  <= UART_RX;
                        end
                        TX:            st <= UART_TX;
                        TX_BYTE:       st <= UART_BYTE;
                        TX_PACK: begin
                            acc <= 0;
                            nb  <= 0;
                            st  <= PACK_READ;
                        end
                        FL_SELECT:     st <= FL_SELECT_S;
                        FL_BYTE:       st <= FL_BYTE_S;
                        FL_WRITE:      st <= FL_WRITE_S;
                        FL_READ:       st <= FL_READ_GO;
                        FL_WAIT:       st <= FL_POLL_SELECT;
                        BYTES_ZERO:    st <= BYTES_ZERO_S;
                        BYTES_CMP:     st <= BYTES_CMP_S;
                        default:       busy <= 0;
                    endcase
                end
            end

            ZERO: begin
                write_coeff(0);
                next_coeff(ZERO);
            end

            PW_READ: begin
                pa_addr <= {ra, idx[7:0]};
                pb_addr <= {rb, idx[7:0]};
                st      <= PW_WAIT;
            end

            PW_WAIT: begin
                st <= PW_OP;
            end

            PW_OP: begin
                if (rop == P_MUL || rop == P_MAC) begin
                    mm_a    <= pa_dout;
                    mm_b    <= pb_dout;
                    mm_go   <= 1;
                    pa_addr <= {rd, idx[7:0]};      // old d[idx], for MAC
                    st      <= PW_MUL;
                end else begin
                    case (rop)
                        P_COPY:  write_coeff(pa_dout);
                        P_ADD:   write_coeff(fadd(pa_dout, pb_dout));
                        default: write_coeff(fsub(pa_dout, pb_dout));
                    endcase
                    next_coeff(PW_READ);
                end
            end

            PW_MUL: begin
                if (mm_v) begin
                    if (rop == P_MAC) begin
                        write_coeff(fadd(pa_dout, mm_r));
                    end else begin
                        write_coeff(mm_r);
                    end
                    next_coeff(PW_READ);
                end
            end

            // Forward: Cooley-Tukey butterflies, len = 128 down to 1, k counting up.
            // Inverse: Gentleman-Sande butterflies, len = 1 up to 128, k counting down,
            //          then every coefficient times 256^-1.
            NTT_READ: begin
                pa_addr <= addr_j;
                pb_addr <= addr_jl;
                wq      <= is_ntt ? zeta_k : Q - zeta_k;
                st      <= NTT_WAIT;
            end

            NTT_WAIT: begin
                st <= NTT_BFLY;
            end

            NTT_BFLY: begin
                if (is_ntt) begin
                    xa   <= pa_dout;
                    mm_a <= pb_dout;
                end else begin
                    xa   <= fadd(pa_dout, pb_dout);
                    mm_a <= fsub(pa_dout, pb_dout);
                end
                mm_b  <= wq;
                mm_go <= 1;
                st    <= NTT_WRITE;
            end

            NTT_WRITE: begin
                if (mm_v) begin
                    pa_addr <= addr_j;
                    pb_addr <= addr_jl;
                    pa_we   <= 1;
                    pb_we   <= 1;
                    if (is_ntt) begin
                        pa_din <= fadd(xa, mm_r);
                        pb_din <= fsub(xa, mm_r);
                    end else begin
                        pa_din <= xa;
                        pb_din <= mm_r;
                    end
                    st <= NTT_READ;

                    if (j_n + 1 == start_n + len_n) begin
                        // end of a block: next twiddle
                        k_n <= is_ntt ? k_n + 1'b1 : k_n - 1'b1;
                        if (start_n + 2 * len_n == 256) begin
                            // end of a layer
                            start_n <= 0;
                            j_n     <= 0;
                            if (is_ntt && len_n == 1) begin
                                done();
                            end else if (!is_ntt && len_n == 128) begin
                                idx <= 0;
                                st  <= SCALE_READ;
                            end else begin
                                len_n <= is_ntt ? len_n >> 1 : len_n << 1;
                            end
                        end else begin
                            start_n <= start_n + 2 * len_n;
                            j_n     <= start_n + 2 * len_n;
                        end
                    end else begin
                        j_n <= j_n + 1'b1;
                    end
                end
            end

            SCALE_READ: begin
                pa_addr <= {rd, idx[7:0]};
                st      <= SCALE_WAIT;
            end

            SCALE_WAIT: begin
                st <= SCALE_MUL;
            end

            SCALE_MUL: begin
                mm_a  <= pa_dout;
                mm_b  <= N_INV;
                mm_go <= 1;
                st    <= SCALE_WRITE;
            end

            SCALE_WRITE: begin
                if (mm_v) begin
                    write_coeff(mm_r);
                    next_coeff(SCALE_READ);
                end
            end

            // Two coefficients v0, v1 go through the 3-step Decompose pipeline:
            //   CHK_*      v0 = a[idx]                         (v1 unused)
            //   MAKEHINT   v0 = a[idx],     v1 = b[idx]
            //   H_W1       v0 = a[2 idx],   v1 = a[2 idx + 1]  (two 4-bit HighBits per byte)
            DEC_READ: begin
                if (rop == H_W1) begin
                    pa_addr <= {ra, idx[6:0], 1'b0};
                    pb_addr <= {ra, idx[6:0], 1'b1};
                end else begin
                    pa_addr <= {ra, idx[7:0]};
                    pb_addr <= {rb, idx[7:0]};
                end
                st <= DEC_WAIT;
            end

            DEC_WAIT: begin
                st <= DEC_LOAD;
            end

            DEC_LOAD: begin
                v0 <= pa_dout;
                v1 <= pb_dout;
                st <= DEC_QUOT;
            end

            DEC_QUOT: begin
                m0 <= dec_quot(v0);
                m1 <= dec_quot(v1);
                st <= DEC_REM;
            end

            DEC_REM: begin
                rr0 <= dec_rem(v0, m0);
                rr1 <= dec_rem(v1, m1);
                st  <= DEC_FINAL;
            end

            DEC_FINAL: begin
                dc0 <= dec_final(rr0, m0);
                dc1 <= dec_final(rr1, m1);
                st  <= DEC_USE;
            end

            DEC_USE: begin
                case (rop)
                    CHK_Z: begin
                        if (abs_centered(v0) >= Z_BOUND) begin
                            rej <= 1;
                        end
                        next_coeff(DEC_READ);
                    end
                    CHK_CT0: begin
                        if (abs_centered(v0) >= GAMMA2) begin
                            rej <= 1;
                        end
                        next_coeff(DEC_READ);
                    end
                    CHK_LOW: begin
                        if (dc0.r0_abs >= LOW_BOUND) begin
                            rej <= 1;
                        end
                        next_coeff(DEC_READ);
                    end
                    P_MAKEHINT: begin
                        // MakeHint (Alg. 39): record the position if the HighBits differ
                        if (dc0.r1 != dc1.r1) begin
                            if (hcnt < OMEGA) begin
                                bw_en   <= 1;
                                bw_addr <= B_HINT + hcnt[8:0];
                                bw_data <= idx[7:0];
                            end
                            hcnt <= hcnt + 1'b1;
                        end
                        idx <= idx + 1'b1;
                        st  <= (idx == 255) ? HINT_COUNT : DEC_READ;
                    end
                    default: begin
                        // H_W1: w1Encode (Alg. 28)
                        if (sh_rdy) begin
                            sh_abs <= 1;
                            sh_in  <= {dc1.r1, dc0.r1};
                            next_coeff(DEC_READ, 127);
                        end
                    end
                endcase
            end

            // HintBitPack: after each polynomial, store the running count (imm = poly index).
            HINT_COUNT: begin
                if (hcnt > OMEGA) begin
                    rej <= 1;
                end else begin
                    bw_en   <= 1;
                    bw_addr <= B_HINT + OMEGA[8:0] + rimm[8:0];
                    bw_data <= hcnt[7:0];
                end
                done();
            end

            // t = t1 * 2^13 + t0 with t0 in (-2^12, 2^12]: d becomes t1, b gets t0 mod q
            P2R_READ: begin
                pa_addr <= {rd, idx[7:0]};
                st      <= P2R_WAIT;
            end

            P2R_WAIT: begin
                st <= P2R_WRITE;
            end

            P2R_WRITE: begin
                pa_addr <= {rd, idx[7:0]};
                pb_addr <= {rb, idx[7:0]};
                pa_we   <= 1;
                pb_we   <= 1;
                if (pa_dout[12:0] > 13'd4096) begin
                    pa_din <= pa_dout[22:13] + 1'b1;
                    pb_din <= Q + pa_dout[12:0] - 23'd8192;
                end else begin
                    pa_din <= pa_dout[22:13];
                    pb_din <= pa_dout[12:0];
                end
                next_coeff(P2R_READ);
            end

            HASH_INIT: begin
                if (sh_rdy) begin
                    sh_init <= 1;
                    sh_256  <= rimm[0];
                    done();
                end
            end

            HASH_ABSORB: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= br_data;
                    next_byte();
                end
            end

            HASH_BYTE: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= rimm[7:0];
                    if (rop == H_NONCE) begin
                        st <= HASH_NONCE_HI;
                    end else begin
                        done();
                    end
                end
            end

            HASH_NONCE_HI: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= rimm[15:8];
                    done();
                end
            end

            HASH_TRNG: begin
                if (sh_rdy && rnd_have) begin
                    sh_abs   <= 1;
                    sh_in    <= rnd_hold;
                    rnd_have <= 0;
                    cnt      <= cnt + 1'b1;
                    if ({1'b0, cnt} + 10'd1 == rimm[9:0]) begin
                        done();
                    end
                end
            end

            HASH_FINISH: begin
                if (sh_rdy) begin
                    sh_fin <= 1;
                    done();
                end
            end

            HASH_SQUEEZE: begin
                if (sh_rdy) begin
                    bw_en   <= 1;
                    bw_addr <= br_addr;
                    bw_data <= sh_out;
                    sh_next <= 1;
                    next_byte();
                end
            end

            // 3 bytes form a 23-bit candidate; keep it if it is < q
            REJA_GET: begin
                if (sh_rdy) begin
                    sq      <= sh_out;
                    sh_next <= 1;
                    st      <= REJA_USE;
                end
            end

            REJA_USE: begin
                st <= REJA_GET;
                case (bc)
                    2'd0: begin
                        b0 <= sq;
                        bc <= 1;
                    end
                    2'd1: begin
                        b1 <= sq;
                        bc <= 2;
                    end
                    default: begin
                        bc <= 0;
                        tz = {sq[6:0], b1, b0};
                        if (tz < Q) begin
                            write_coeff(tz);
                            next_coeff(REJA_GET);
                        end
                    end
                endcase
            end

            // Every byte gives two nibbles b (low first); keep 4 - b if b < 9
            ETA_GET: begin
                if (sh_rdy) begin
                    b0      <= sh_out;
                    sh_next <= 1;
                    half    <= 0;
                    st      <= ETA_USE;
                end
            end

            ETA_USE: begin
                nib = half ? b0[7:4] : b0[3:0];
                half <= 1;
                st   <= half ? ETA_GET : ETA_USE;
                if (nib < 9) begin
                    if (nib <= 4) begin
                        write_coeff(23'd4 - nib);
                    end else begin
                        write_coeff(Q + 23'd4 - nib);
                    end
                    idx <= idx + 1'b1;
                    if (idx == 255) begin
                        done();
                    end
                end
            end

            // 20-bit little-endian chunks b give coefficients gamma1 - b
            MASK_GET: begin
                if (sh_rdy) begin
                    sq      <= sh_out;
                    sh_next <= 1;
                    st      <= MASK_USE;
                end
            end

            MASK_USE: begin
                st <= MASK_GET;
                nacc = acc | ({20'd0, sq} << nb);
                nnb  = nb + 8;
                if (nnb >= 20) begin
                    if (nacc[19:0] <= GAMMA1) begin
                        write_coeff(GAMMA1 - nacc[19:0]);
                    end else begin
                        write_coeff(Q + GAMMA1 - nacc[19:0]);
                    end
                    acc <= nacc >> 20;
                    nb  <= nnb - 20;
                    idx <= idx + 1'b1;
                    if (idx == 255) begin
                        done();
                    end
                end else begin
                    acc <= nacc;
                    nb  <= nnb[4:0];
                end
            end

            // First 8 bytes of sign bits. Then for i = 207 .. 255: read bytes j until j <= i;
            // c[i] = c[j]; c[j] = +-1.
            BALL_SIGNS: begin
                if (sh_rdy) begin
                    sh_next <= 1;
                    signs   <= {sh_out, signs[63:8]};
                    cnt     <= cnt + 1'b1;
                    if (cnt == 7) begin
                        idx <= 207;
                        st  <= BALL_GET;
                    end
                end
            end

            BALL_GET: begin
                if (sh_rdy) begin
                    sh_next <= 1;
                    if ({1'b0, sh_out} <= idx) begin
                        jb      <= sh_out;
                        pa_addr <= {rd, sh_out};
                        st      <= BALL_WAIT;
                    end
                end
            end

            BALL_WAIT: begin
                st <= BALL_MOVE;
            end

            // c[i] = c[j]
            BALL_MOVE: begin
                write_coeff(pa_dout);
                st <= BALL_SET;
            end

            // c[j] = (-1)^sign
            BALL_SET: begin
                pa_addr <= {rd, jb};
                pa_din  <= signs[0] ? Q - 1'b1 : 23'd1;
                pa_we   <= 1;
                signs   <= signs >> 1;
                next_coeff(BALL_GET);
            end

            UART_RX: begin
                if (rx_valid) begin
                    bw_en   <= 1;
                    bw_addr <= br_addr;
                    bw_data <= rx_data;
                    tmo     <= 0;
                    next_byte();
                end else if (tmo == RX_TIMEOUT) begin
                    abort <= 1;
                    done();
                end else begin
                    tmo <= tmo + 1'b1;
                end
            end

            UART_TX: begin
                if (tx_rdy) begin
                    tx_data  <= br_data;
                    tx_start <= 1;
                    next_byte();
                end
            end

            UART_BYTE: begin
                if (tx_rdy) begin
                    tx_data  <= rimm[7:0];
                    tx_start <= 1;
                    done();
                end
            end

            // Bit-packed, LSB first. imm 0: t1, 10 bits (SimpleBitPack).
            //                        imm 1: gamma1 - z, 20 bits (BitPack).
            PACK_READ: begin
                pa_addr <= {ra, idx[7:0]};
                st      <= PACK_WAIT;
            end

            PACK_WAIT: begin
                st <= PACK_LOAD;
            end

            PACK_LOAD: begin
                tz = fsub(GAMMA1, pa_dout);
                if (rimm[0]) begin
                    acc <= acc | ({8'd0, tz[19:0]} << nb);
                    nb  <= nb + 5'd20;
                end else begin
                    acc <= acc | ({18'd0, pa_dout[9:0]} << nb);
                    nb  <= nb + 5'd10;
                end
                st <= PACK_SEND;
            end

            PACK_SEND: begin
                if (nb >= 8) begin
                    if (tx_rdy) begin
                        tx_data  <= acc[7:0];
                        tx_start <= 1;
                        acc      <= acc >> 8;
                        nb       <= nb - 5'd8;
                    end
                end else begin
                    next_coeff(PACK_READ);
                end
            end

            FL_SELECT_S: begin
                if (f_rdy) begin
                    f_cs_set <= 1;
                    f_cs_sel <= rimm[0];
                    st       <= FL_DONE;
                end
            end

            FL_BYTE_S: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= rimm[7:0];
                    st    <= FL_DONE;
                end
            end

            FL_WRITE_S: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= br_data;
                    cnt   <= cnt + 1'b1;
                    if (cnt == rlen - 1) begin
                        st <= FL_DONE;
                    end
                end
            end

            FL_READ_GO: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h00;
                    st    <= FL_READ_STORE;
                end
            end

            FL_READ_STORE: begin
                if (f_rdy) begin
                    bw_en   <= 1;
                    bw_addr <= br_addr;
                    bw_data <= f_dout;
                    cnt     <= cnt + 1'b1;
                    if (cnt == rlen - 1) begin
                        done();
                    end else begin
                        st <= FL_READ_GO;
                    end
                end
            end

            // Read the status register (command 05) until bit 0 (write in progress) is clear.
            FL_POLL_SELECT: begin
                if (f_rdy) begin
                    f_cs_set <= 1;
                    f_cs_sel <= 1;
                    st       <= FL_POLL_CMD;
                end
            end

            FL_POLL_CMD: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h05;
                    st    <= FL_POLL_GO;
                end
            end

            FL_POLL_GO: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h00;
                    st    <= FL_POLL_CHECK;
                end
            end

            FL_POLL_CHECK: begin
                if (f_rdy) begin
                    if (f_dout[0]) begin
                        f_go  <= 1;
                        f_din <= 8'h00;
                    end else begin
                        f_cs_set <= 1;
                        f_cs_sel <= 0;
                        st       <= FL_DONE;
                    end
                end
            end

            FL_DONE: begin
                if (f_rdy) begin
                    done();
                end
            end

            BYTES_ZERO_S: begin
                bw_en   <= 1;
                bw_addr <= br_addr;
                bw_data <= 0;
                next_byte();
            end

            BYTES_CMP_S: begin
                if (br_data != bc_data) begin
                    rej <= 1;
                end
                next_byte();
            end

            default: begin
                st <= IDLE;
            end
        endcase
    end

endmodule
