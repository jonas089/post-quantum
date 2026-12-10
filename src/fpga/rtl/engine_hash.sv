// REVIEW: CRYPTO. Engine unit 3 of 4: SHAKE input / output and the samplers.
//
//   instruction    reads                         writes                    FIPS 204
//   H_INIT         -                             SHAKE (new hash)          imm 1 = SHAKE256, 0 = SHAKE128
//   H_ABSORB       bytes[imm .. imm+len)         SHAKE
//   H_BYTE         imm (1 byte)                  SHAKE
//   H_NONCE        imm (2 bytes, low first)      SHAKE                     IntegerToBytes(imm, 2)
//   H_TRNG         imm bytes from the TRNG       SHAKE
//   H_FINISH       -                             SHAKE (pad and permute)
//   H_SQUEEZE      SHAKE                         bytes[imm .. imm+len)
//   SAMPLE_A       SHAKE                         d                         RejNTTPoly (Alg. 30)
//   SAMPLE_ETA     SHAKE                         d                         RejBoundedPoly (Alg. 31)
//   SAMPLE_MASK    SHAKE                         d                         one polynomial of ExpandMask (Alg. 34)
//   SAMPLE_BALL    SHAKE, d                      d                         SampleInBall (Alg. 29)
//
// d is a polynomial slot. The SHAKE core itself is in engine.sv (H_W1 in
// engine_decompose.sv absorbs into it too); this unit sends it one command at a time,
// whenever sh_rdy is high.
//
// State kept between instructions: only the SHAKE state. A hash is always the sequence
//   H_INIT, absorb instructions, H_FINISH, then H_SQUEEZE or one sampler.
// SAMPLE_BALL also expects d to be all zero (the program runs P_ZERO first).
// Every register below is set again when an instruction starts.
module engine_hash
    import mldsa_math::*;
    import isa::*;
(
    input  logic        clk,

    // The instruction. op, d, imm, len stay as they are until busy drops.
    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  d,
    input  logic [15:0] imm,
    input  logic [7:0]  len,
    output logic        busy = 0,

    // SHAKE commands (see primitives.sv).
    input  logic        sh_rdy,
    input  logic [7:0]  sh_out,
    output logic        sh_init = 0,
    output logic        sh_256  = 0,
    output logic        sh_abs  = 0,
    output logic [7:0]  sh_in   = 0,
    output logic        sh_fin  = 0,
    output logic        sh_next = 0,

    // TRNG: a new byte whenever rnd_valid pulses.
    input  logic [7:0]  rnd_data,
    input  logic        rnd_valid,

    // Byte RAM: bytes[b_addr] is read (H_ABSORB) or written (H_SQUEEZE).
    output logic [8:0]  b_addr,
    input  logic [7:0]  b_rdata,
    output logic        bw_en   = 0,
    output logic [8:0]  bw_addr = 0,
    output logic [7:0]  bw_data = 0,

    // Polynomial RAM. Address = {slot, index}. Port A is only used by SAMPLE_BALL.
    output logic [13:0] pa_addr = 0,
    output logic        pa_we   = 0,
    output coeff_t      pa_din  = 0,
    input  coeff_t      pa_dout,
    output logic [13:0] pb_addr = 0,
    output logic        pb_we   = 0,
    output coeff_t      pb_din  = 0
);

    typedef enum logic [4:0] {
        IDLE,
        // H_*
        HASH_INIT, HASH_ABSORB, HASH_BYTE, HASH_NONCE_HI, HASH_TRNG, HASH_FINISH, HASH_SQUEEZE,
        // SAMPLE_A
        REJA_GET, REJA_USE,
        // SAMPLE_ETA
        ETA_GET, ETA_USE,
        // SAMPLE_MASK
        MASK_GET, MASK_USE,
        // SAMPLE_BALL
        BALL_SIGNS, BALL_GET, BALL_WAIT, BALL_MOVE, BALL_SET
    } state_t;

    state_t st = IDLE;

    logic [8:0]  idx = 0;       // coefficient index
    logic [8:0]  cnt = 0;       // byte index

    assign b_addr = imm[8:0] + cnt;

    // The newest TRNG byte, until H_TRNG has used it.
    logic [7:0]  rnd_hold = 0;
    logic        rnd_have = 0;

    // SAMPLE_A
    logic [7:0]  b0 = 0;        // first and second byte of a candidate
    logic [7:0]  b1 = 0;
    logic [1:0]  bc = 0;        // how many bytes of the candidate are there
    // SAMPLE_ETA (also uses b0 for the current byte)
    logic        half = 0;      // which nibble
    // SAMPLE_MASK
    logic [27:0] acc = 0;       // bit buffer
    logic [4:0]  nb  = 0;       // number of bits in acc
    // SAMPLE_A, SAMPLE_MASK
    logic [7:0]  sq = 0;        // squeezed byte
    // SAMPLE_BALL
    logic [63:0] signs = 0;     // sign bits
    logic [7:0]  jb    = 0;     // position j

    // blocking temporaries (used only inside one state)
    coeff_t      tz;
    logic [27:0] nacc;
    logic [5:0]  nnb;
    logic [3:0]  nib;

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

    // Next byte: finish after `len` bytes.
    task automatic next_byte();
        cnt <= cnt + 1'b1;
        if (cnt == len - 1) begin
            done();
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
        sh_init <= 0;
        sh_abs  <= 0;
        sh_fin  <= 0;
        sh_next <= 0;
        bw_en   <= 0;
        pa_we   <= 0;
        pb_we   <= 0;

        if (rnd_valid) begin
            rnd_hold <= rnd_data;
            rnd_have <= 1;
        end

        case (st)

            IDLE: begin
                if (start) begin
                    idx  <= 0;
                    cnt  <= 0;
                    busy <= 1;
                    case (op)
                        H_INIT:      st <= HASH_INIT;
                        H_ABSORB:    st <= HASH_ABSORB;
                        H_BYTE:      st <= HASH_BYTE;
                        H_NONCE:     st <= HASH_BYTE;
                        H_TRNG:      st <= HASH_TRNG;
                        H_FINISH:    st <= HASH_FINISH;
                        H_SQUEEZE:   st <= HASH_SQUEEZE;
                        SAMPLE_A: begin
                            bc <= 0;
                            st <= REJA_GET;
                        end
                        SAMPLE_ETA:  st <= ETA_GET;
                        SAMPLE_MASK: begin
                            acc <= 0;
                            nb  <= 0;
                            st  <= MASK_GET;
                        end
                        SAMPLE_BALL: st <= BALL_SIGNS;
                        default:     busy <= 0;
                    endcase
                end
            end

            // ---- H_INIT

            HASH_INIT: begin
                if (sh_rdy) begin
                    sh_init <= 1;
                    sh_256  <= imm[0];
                    done();
                end
            end

            // ---- H_ABSORB

            HASH_ABSORB: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= b_rdata;
                    next_byte();
                end
            end

            // ---- H_BYTE, H_NONCE

            HASH_BYTE: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= imm[7:0];
                    if (op == H_NONCE) begin
                        st <= HASH_NONCE_HI;
                    end else begin
                        done();
                    end
                end
            end

            HASH_NONCE_HI: begin
                if (sh_rdy) begin
                    sh_abs <= 1;
                    sh_in  <= imm[15:8];
                    done();
                end
            end

            // ---- H_TRNG: every TRNG byte is used once

            HASH_TRNG: begin
                if (sh_rdy && rnd_have) begin
                    sh_abs   <= 1;
                    sh_in    <= rnd_hold;
                    rnd_have <= 0;
                    cnt      <= cnt + 1'b1;
                    if ({1'b0, cnt} + 10'd1 == imm[9:0]) begin
                        done();
                    end
                end
            end

            // ---- H_FINISH

            HASH_FINISH: begin
                if (sh_rdy) begin
                    sh_fin <= 1;
                    done();
                end
            end

            // ---- H_SQUEEZE

            HASH_SQUEEZE: begin
                if (sh_rdy) begin
                    bw_en   <= 1;
                    bw_addr <= b_addr;
                    bw_data <= sh_out;
                    sh_next <= 1;
                    next_byte();
                end
            end

            // ---- SAMPLE_A: 3 bytes form a 23-bit candidate; keep it if it is < q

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

            // ---- SAMPLE_ETA: every byte gives two nibbles b (low first); keep 4 - b if b < 9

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

            // ---- SAMPLE_MASK: 20-bit little-endian chunks b give coefficients gamma1 - b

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

            // ---- SAMPLE_BALL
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
                        pa_addr <= {d, sh_out};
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
                pa_addr <= {d, jb};
                pa_din  <= signs[0] ? Q - 1'b1 : 23'd1;
                pa_we   <= 1;
                signs   <= signs >> 1;
                next_coeff(BALL_GET);
            end

            default: begin
                st <= IDLE;
            end
        endcase
    end

endmodule
