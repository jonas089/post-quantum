// REVIEW: CRYPTO. Engine unit 2 of 4: the norm checks and everything built on Decompose
// (Alg. 36: x = r1 * 2*gamma2 + r0).
//
//   instruction    reads    writes                          FIPS 204
//   CHK_Z          a        reject                          ||a|| >= gamma1 - beta
//   CHK_CT0        a        reject                          ||a|| >= gamma2
//   CHK_LOW        a        reject                          ||LowBits(a)|| >= gamma2 - beta
//   P_MAKEHINT     a, b     bytes at B_HINT, reject         Alg. 39 + HintBitPack (Alg. 20)
//   H_W1           a        128 bytes absorbed into SHAKE   w1Encode (Alg. 28) of HighBits(a)
//
// a, b are polynomial slots. `reject` is a one-clock pulse; the engine keeps the flag.
//
// State kept between instructions: hcnt, the number of hints so far in this signature.
// P_MAKEHINT is called once per polynomial (imm = 0 .. K-1) and imm = 0 clears hcnt.
// H_W1 needs a SHAKE that has been started (H_INIT) and not yet finished.
//
// Every coefficient goes through the same states:
//   DEC_READ -> DEC_WAIT -> DEC_LOAD   read it from the polynomial RAM
//   DEC_QUOT -> DEC_REM -> DEC_FINAL   Decompose, in three steps (mldsa_math.sv)
//   DEC_USE                            what the instruction does with the result
module engine_decompose
    import mldsa_math::*;
    import isa::*;
(
    input  logic        clk,

    // The instruction. op, a, b, imm stay as they are until busy drops.
    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  a,
    input  logic [5:0]  b,
    input  logic [15:0] imm,            // P_MAKEHINT: index of the polynomial
    output logic        busy   = 0,
    output logic        reject = 0,

    // Polynomial RAM, read only. Address = {slot, index}.
    output logic [13:0] pa_addr = 0,
    input  coeff_t      pa_dout,
    output logic [13:0] pb_addr = 0,
    input  coeff_t      pb_dout,

    // Byte RAM, write only (the hint).
    output logic        bw_en   = 0,
    output logic [8:0]  bw_addr = 0,
    output logic [7:0]  bw_data = 0,

    // SHAKE, absorb only (H_W1).
    input  logic        sh_rdy,
    output logic        sh_abs = 0,
    output logic [7:0]  sh_in  = 0
);

    typedef enum logic [3:0] {
        IDLE,
        DEC_READ, DEC_WAIT, DEC_LOAD, DEC_QUOT, DEC_REM, DEC_FINAL, DEC_USE,
        HINT_COUNT
    } state_t;

    state_t st = IDLE;

    logic [8:0]  idx = 0;       // coefficient index (H_W1: byte index)

    // Two coefficients side by side:
    //   CHK_*        v0 = a[idx]                         (v1 unused)
    //   P_MAKEHINT   v0 = a[idx],     v1 = b[idx]
    //   H_W1         v0 = a[2 idx],   v1 = a[2 idx + 1]  (two 4-bit HighBits per byte)
    coeff_t      v0  = 0;
    coeff_t      v1  = 0;
    logic [4:0]  m0  = 0;
    logic [4:0]  m1  = 0;
    logic [19:0] rr0 = 0;
    logic [19:0] rr1 = 0;
    decomp_t     dc0 = 0;
    decomp_t     dc1 = 0;

    logic [10:0] hcnt = 0;      // hints so far in this signature

    // The instruction is finished.
    task automatic done();
        busy <= 0;
        st   <= IDLE;
    endtask

    // Next coefficient, or finish after index `last`.
    task automatic next_coeff(logic [8:0] last = 255);
        idx <= idx + 1'b1;
        if (idx == last) begin
            done();
        end else begin
            st <= DEC_READ;
        end
    endtask

    always_ff @(posedge clk) begin
        // one-clock pulses
        reject <= 0;
        bw_en  <= 0;
        sh_abs <= 0;

        case (st)

            IDLE: begin
                if (start) begin
                    idx  <= 0;
                    busy <= 1;
                    case (op)
                        CHK_Z:   st <= DEC_READ;
                        CHK_CT0: st <= DEC_READ;
                        CHK_LOW: st <= DEC_READ;
                        H_W1:    st <= DEC_READ;
                        P_MAKEHINT: begin
                            if (imm == 0) begin
                                hcnt <= 0;      // first polynomial of a signature
                            end
                            st <= DEC_READ;
                        end
                        default: busy <= 0;
                    endcase
                end
            end

            // ---- read

            DEC_READ: begin
                if (op == H_W1) begin
                    pa_addr <= {a, idx[6:0], 1'b0};
                    pb_addr <= {a, idx[6:0], 1'b1};
                end else begin
                    pa_addr <= {a, idx[7:0]};
                    pb_addr <= {b, idx[7:0]};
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

            // ---- Decompose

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

            // ---- use

            DEC_USE: begin
                case (op)
                    CHK_Z: begin
                        if (abs_centered(v0) >= Z_BOUND) begin
                            reject <= 1;
                        end
                        next_coeff();
                    end
                    CHK_CT0: begin
                        if (abs_centered(v0) >= GAMMA2) begin
                            reject <= 1;
                        end
                        next_coeff();
                    end
                    CHK_LOW: begin
                        if (dc0.r0_abs >= LOW_BOUND) begin
                            reject <= 1;
                        end
                        next_coeff();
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
                        // H_W1: w1Encode (Alg. 28), one byte per two coefficients
                        if (sh_rdy) begin
                            sh_abs <= 1;
                            sh_in  <= {dc1.r1, dc0.r1};
                            next_coeff(127);
                        end
                    end
                endcase
            end

            // HintBitPack: after each polynomial, store the running count. More than
            // omega hints in total: reject.
            HINT_COUNT: begin
                if (hcnt > OMEGA) begin
                    reject <= 1;
                end else begin
                    bw_en   <= 1;
                    bw_addr <= B_HINT + OMEGA[8:0] + imm[8:0];
                    bw_data <= hcnt[7:0];
                end
                done();
            end

            default: begin
                st <= IDLE;
            end
        endcase
    end

endmodule
