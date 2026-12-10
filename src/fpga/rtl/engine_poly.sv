// REVIEW: CRYPTO. Engine unit 1 of 4: polynomial arithmetic.
//
//   instruction      reads              writes       FIPS 204
//   P_ZERO           -                  d
//   P_COPY           a                  d
//   P_ADD            a, b               d
//   P_SUB            a, b               d
//   P_MUL            a, b               d            Alg. 45 (one polynomial)
//   P_NTT            d                  d            Alg. 41
//   P_INTT           d                  d            Alg. 42
//   P_POWER2ROUND    d                  d, b         Alg. 35: d = t1, b = t0 mod q
//
// d, a, b are polynomial slots. Nothing here depends on an earlier instruction: every
// register below is set again when an instruction starts.
//
// Polynomial RAM reads take 2 clocks (address, then data), so every instruction is a
// "read -> wait -> use" sequence of states, repeated for idx = 0 .. 255.
module engine_poly
    import mldsa_math::*;
    import isa::*;
(
    input  logic        clk,

    // The instruction. op, d, a, b stay as they are until busy drops.
    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  d,
    input  logic [5:0]  a,
    input  logic [5:0]  b,
    output logic        busy = 0,

    // Polynomial RAM, both ports. Address = {slot, index}.
    output logic [13:0] pa_addr = 0,
    output logic        pa_we   = 0,
    output coeff_t      pa_din  = 0,
    input  coeff_t      pa_dout,
    output logic [13:0] pb_addr = 0,
    output logic        pb_we   = 0,
    output coeff_t      pb_din  = 0,
    input  coeff_t      pb_dout
);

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

    typedef enum logic [4:0] {
        IDLE,
        ZERO,
        // P_COPY, P_ADD, P_SUB, P_MUL
        PW_READ, PW_WAIT, PW_OP, PW_MUL,
        // P_NTT, P_INTT
        NTT_READ, NTT_WAIT, NTT_BFLY, NTT_WRITE, NTT_NEXT,
        // P_INTT: the final multiplication by 256^-1
        SCALE_READ, SCALE_WAIT, SCALE_MUL, SCALE_WRITE,
        // P_POWER2ROUND
        P2R_READ, P2R_WAIT, P2R_WRITE
    } state_t;

    state_t st = IDLE;

    logic [8:0] idx = 0;        // coefficient index

    // NTT loop counters (same loop order as ntt.rs)
    logic [8:0] len_n   = 0;
    logic [8:0] start_n = 0;
    logic [8:0] j_n     = 0;
    logic [7:0] k_n     = 0;    // index of the current twiddle
    coeff_t     wq      = 0;    // twiddle of the current butterfly
    coeff_t     xa      = 0;    // butterfly input kept while the multiplier runs

    coeff_t zeta_k;
    assign zeta_k = zetas[k_n];

    logic is_ntt;
    assign is_ntt = (op == P_NTT);

    logic [13:0] addr_j;        // NTT butterfly addresses: {slot, j} and {slot, j + len}
    logic [13:0] addr_jl;
    assign addr_j  = {d, j_n[7:0]};
    assign addr_jl = {d, j_n[7:0] + len_n[7:0]};

    // The instruction is finished.
    task automatic done();
        busy <= 0;
        st   <= IDLE;
    endtask

    // Next coefficient: continue in state `again`, or finish after index 255.
    task automatic next_coeff(state_t again);
        idx <= idx + 1'b1;
        if (idx == 255) begin
            done();
        end else begin
            st <= again;
        end
    endtask

    // d[idx] = v
    task automatic write_coeff(coeff_t v);
        pb_addr <= {d, idx[7:0]};
        pb_din  <= v;
        pb_we   <= 1;
    endtask

    always_ff @(posedge clk) begin
        // one-clock pulses
        pa_we <= 0;
        pb_we <= 0;
        mm_go <= 0;

        case (st)

            IDLE: begin
                if (start) begin
                    idx  <= 0;
                    busy <= 1;
                    case (op)
                        P_ZERO:        st <= ZERO;
                        P_COPY:        st <= PW_READ;
                        P_ADD:         st <= PW_READ;
                        P_SUB:         st <= PW_READ;
                        P_MUL:         st <= PW_READ;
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
                        default:       busy <= 0;
                    endcase
                end
            end

            // ---- P_ZERO: d = 0

            ZERO: begin
                write_coeff(0);
                next_coeff(ZERO);
            end

            // ---- P_COPY, P_ADD, P_SUB, P_MUL: coefficient by coefficient

            PW_READ: begin
                pa_addr <= {a, idx[7:0]};
                pb_addr <= {b, idx[7:0]};
                st      <= PW_WAIT;
            end

            PW_WAIT: begin
                st <= PW_OP;
            end

            PW_OP: begin
                if (op == P_MUL) begin
                    mm_a  <= pa_dout;
                    mm_b  <= pb_dout;
                    mm_go <= 1;
                    st    <= PW_MUL;
                end else begin
                    case (op)
                        P_COPY:  write_coeff(pa_dout);
                        P_ADD:   write_coeff(fadd(pa_dout, pb_dout));
                        default: write_coeff(fsub(pa_dout, pb_dout));
                    endcase
                    next_coeff(PW_READ);
                end
            end

            PW_MUL: begin
                if (mm_v) begin
                    write_coeff(mm_r);
                    next_coeff(PW_READ);
                end
            end

            // ---- P_NTT, P_INTT, in place on d
            // Forward: Cooley-Tukey butterflies, len = 128 down to 1, k counting up.
            // Inverse: Gentleman-Sande butterflies, len = 1 up to 128, k counting down,
            //          then every coefficient times 256^-1.
            // One butterfly: NTT_READ -> NTT_WAIT -> NTT_BFLY -> NTT_WRITE, then NTT_NEXT
            // moves to the next one.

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
                    st <= NTT_NEXT;
                end
            end

            // The loops of FIPS 204 Alg. 41 / 42, one step at a time:
            //   for each layer len:
            //     for each block start (one twiddle k per block):
            //       for j = start .. start + len - 1: butterfly (j, j + len)
            NTT_NEXT: begin
                st <= NTT_READ;
                if (j_n + 1 < start_n + len_n) begin
                    // next j in this block
                    j_n <= j_n + 1'b1;
                end else if (start_n + 2 * len_n < 256) begin
                    // next block: new twiddle
                    start_n <= start_n + 2 * len_n;
                    j_n     <= start_n + 2 * len_n;
                    k_n     <= is_ntt ? k_n + 1'b1 : k_n - 1'b1;
                end else if (is_ntt ? len_n != 1 : len_n != 128) begin
                    // next layer: new twiddle
                    len_n   <= is_ntt ? len_n >> 1 : len_n << 1;
                    start_n <= 0;
                    j_n     <= 0;
                    k_n     <= is_ntt ? k_n + 1'b1 : k_n - 1'b1;
                end else if (is_ntt) begin
                    // last layer done
                    done();
                end else begin
                    // inverse: scale by 256^-1
                    idx <= 0;
                    st  <= SCALE_READ;
                end
            end

            SCALE_READ: begin
                pa_addr <= {d, idx[7:0]};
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

            // ---- P_POWER2ROUND
            // t = t1 * 2^13 + t0 with t0 in (-2^12, 2^12]: d becomes t1, b gets t0 mod q

            P2R_READ: begin
                pa_addr <= {d, idx[7:0]};
                st      <= P2R_WAIT;
            end

            P2R_WAIT: begin
                st <= P2R_WRITE;
            end

            P2R_WRITE: begin
                pa_addr <= {d, idx[7:0]};
                pb_addr <= {b, idx[7:0]};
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

            default: begin
                st <= IDLE;
            end
        endcase
    end

endmodule
