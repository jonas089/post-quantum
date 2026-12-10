// The instruction set of the hardware key, its memory map, and the helpers that
// mldsa_algorithm.sv and commands.sv use to write programs. One function per instruction
// appends it to `prog`. sequencer.sv runs the program; engine.sv and its four units
// (engine_*.sv) execute the instructions.
//
// The memory map marks every location SECRET or public. Only public data may ever be sent
// to the host (see commands.sv).
package isa;

    // Byte memory, 512 bytes.
    //                                          size  contents
    localparam logic [8:0] B_XI    = 9'h000;  // 32    SECRET  seed xi (at power-up: flash record xi || check)
    localparam logic [8:0] B_RHO   = 9'h020;  // 32    public  rho (KeyGen squeezes rho | rho' | K from here)
    localparam logic [8:0] B_RHOP  = 9'h040;  // 64    SECRET  rho' (only needed during KeyGen, then scratch)
    localparam logic [8:0] B_K     = 9'h080;  // 32    SECRET  K
    localparam logic [8:0] B_MU    = 9'h0A0;  // 64    public  mu (from the host)
    localparam logic [8:0] B_RND   = 9'h0E0;  // 32    SECRET  rnd
    localparam logic [8:0] B_RHOPP = 9'h100;  // 64    SECRET  rho''
    localparam logic [8:0] B_CT    = 9'h140;  // 48    public  c~ (once a signature is accepted)
    localparam logic [8:0] B_HINT  = 9'h170;  // 61    public  HintBitPack(h): 55 positions + 6 counts

    // Polynomial memory: 64 slots of 256 coefficients. Instruction operands are slot_t: a slot
    // number, plus I and/or J to add the sequencer's loop counters i and j
    // (S1H + J = the slot of NTT(s1[j])).
    typedef logic [7:0] slot_t;

    localparam slot_t I = 8'h40;
    localparam slot_t J = 8'h80;

    //                                 slots          contents
    localparam slot_t S1H  = 0;   // 5      SECRET  NTT(s1)
    localparam slot_t S2H  = 5;   // 6      SECRET  NTT(s2)
    localparam slot_t T    = 11;  // 6      public  t, then t1
    localparam slot_t Y    = 17;  // 5      SECRET  y
    localparam slot_t YH   = 22;  // 5      SECRET  NTT(y), then z (public once accepted)
    localparam slot_t W    = 27;  // 6      SECRET  w, then w - c*s2
    localparam slot_t C    = 33;  // 1      SECRET  NTT(c) (until accepted)
    localparam slot_t AT   = 34;  // 1      public  one entry of A
    localparam slot_t TMP  = 35;  // 1      SECRET  scratch
    localparam slot_t TMP2 = 36;  // 1      SECRET  scratch
    localparam slot_t T0H  = 37;  // 6      SECRET  NTT(t0)

    // Status byte at the start of every reply to the host.
    localparam logic [7:0] ST_OK     = 8'h00;
    localparam logic [7:0] ST_NOKEY  = 8'h01;
    localparam logic [7:0] ST_DENIED = 8'h02;  // button not pressed in time
    localparam logic [7:0] ST_BADCMD = 8'h03;
    localparam logic [7:0] ST_FLASH  = 8'h04;  // key generated, but saving it to flash failed

    // The key record xi || SHAKE256(xi)[0:16] lives in this 64 KB flash sector, above the
    // bitstream (address 0x3F0000 of the 4 MB flash).
    localparam logic [7:0] F_SECTOR = 8'h3F;

    typedef enum logic [5:0] {
        // ---- engine_poly.sv: polynomials (d, a, b are slots; coefficient-wise unless noted)
        P_ZERO,         // d = 0
        P_COPY,         // d = a
        P_ADD,          // d = a + b
        P_SUB,          // d = a - b
        P_MUL,          // d = a * b  (NTT domain)
        P_MAC,          // d = d + a * b  (NTT domain)
        P_NTT,          // d = NTT(d)
        P_INTT,         // d = NTT^-1(d)
        P_POWER2ROUND,  // (d, b) = Power2Round(d): d becomes t1, b gets t0

        // ---- engine_decompose.sv: norm checks and Decompose (a, b are slots)
        CHK_Z,          // reject if ||a|| >= gamma1 - beta
        CHK_LOW,        // reject if ||LowBits(a)|| >= gamma2 - beta
        CHK_CT0,        // reject if ||a|| >= gamma2
        P_MAKEHINT,     // hint where HighBits(a) != HighBits(b); positions -> B_HINT, imm = poly index
        H_W1,           // absorb w1Encode(a) (128 bytes) into the hash

        // ---- engine_hash.sv: SHAKE
        H_INIT,         // start a new hash: imm 1 = SHAKE256, 0 = SHAKE128
        H_ABSORB,       // absorb bytes[imm .. imm+len)
        H_BYTE,         // absorb one byte: value
        H_NONCE,        // absorb two bytes, little endian: value
        H_TRNG,         // absorb imm bytes from the on-chip TRNG
        H_FINISH,       // pad and permute
        H_SQUEEZE,      // squeeze into bytes[imm .. imm+len)

        // ---- engine_hash.sv: samplers, reading from the hash output
        SAMPLE_A,       // d = RejNTTPoly (Alg. 30)
        SAMPLE_ETA,     // d = RejBoundedPoly (Alg. 31)
        SAMPLE_MASK,    // d = one polynomial of ExpandMask (Alg. 34)
        SAMPLE_BALL,    // d = SampleInBall (Alg. 29); d must be zero before

        // ---- engine_io.sv: UART (the only way data leaves the chip, apart from the flash record)
        RX,             // host -> bytes[imm .. imm+len)
        TX,             // bytes[imm .. imm+len) -> host
        TX_BYTE,        // send imm
        TX_PACK,        // send a bit-packed: imm 0 = t1 (10 bits), imm 1 = gamma1 - z (20 bits)

        // ---- engine_io.sv: SPI flash and byte memory
        FL_SELECT,      // flash chip select: imm 1 = select, 0 = deselect
        FL_BYTE,        // send imm
        FL_WRITE,       // send bytes[imm .. imm+len)
        FL_READ,        // receive into bytes[imm .. imm+len)
        FL_WAIT,        // poll the flash status register until a write / erase is done
        BYTES_ZERO,     // bytes[imm .. imm+len) = 0
        BYTES_CMP,      // reject if bytes[imm .. imm+len) != bytes[8*d .. 8*d+len)

        // ---- sequencer (JMP and everything after it)
        JMP,            // goto target
        CALL,           // ret = next instruction; goto target (one level only)
        RET,            // goto ret
        SET_I,          // i = 0
        SET_J,          // j = 0
        LOOP_I,         // if (++i < imm) goto target
        LOOP_J,         // if (++j < imm) goto target
        REJ_CLEAR,      // reject flag = 0
        IF_REJ,         // if (reject flag) goto target
        KAPPA_ZERO,     // kappa = 0
        KAPPA_ADD,      // kappa += imm
        WAIT_CMD,       // wait for a command byte from the host
        IF_CMD,         // if (command == imm) goto target
        IF_NOKEY,       // if (!key_valid) goto target
        SET_KEY,        // key_valid = imm
        WAIT_BUTTON     // wait for a button press; after the timeout goto target
    } op_t;

    // "value" operand: imm plus loop counters.
    typedef enum logic [1:0] {
        V_IMM,
        V_PLUS_I,
        V_PLUS_J,
        V_PLUS_KAPPA_I
    } vsel_t;

    typedef struct packed {
        op_t         op;
        slot_t       d;
        slot_t       a;
        slot_t       b;
        logic [15:0] imm;     // address, count or constant
        logic [7:0]  len;     // byte count
        vsel_t       vsel;
        logic [7:0]  target;  // jump target
    } instr_t;

    typedef instr_t [0:255] program_t;

    // Where the command loop starts (commands.sv puts it there).
    localparam logic [7:0] PC_MAIN = 1;

    localparam int SHAKE128 = 0;
    localparam int SHAKE256 = 1;

    // The program being built: next free position, and the currently open loops.
    program_t prog;
    int pc;
    int loop_i, loop_j;
    int n_i, n_j;

    function void emit(op_t op, slot_t d = 0, slot_t a = 0, slot_t b = 0, int imm = 0,
                       int len = 0, vsel_t vsel = V_IMM, int target = 0);
        prog[pc] = '{op: op, d: d, a: a, b: b, imm: imm, len: len, vsel: vsel, target: target};
        pc++;
    endfunction

    // loops: for_i(n); ... end_i(); runs the body for i = 0 .. n-1 (the same for j)
    function void for_i(int n);
        emit(SET_I);
        loop_i = pc;
        n_i = n;
    endfunction

    function void end_i();
        emit(LOOP_I, .imm(n_i), .target(loop_i));
    endfunction

    function void for_j(int n);
        emit(SET_J);
        loop_j = pc;
        n_j = n;
    endfunction

    function void end_j();
        emit(LOOP_J, .imm(n_j), .target(loop_j));
    endfunction

    // polynomials
    function void zero(slot_t d);
        emit(P_ZERO, d);
    endfunction

    function void copy(slot_t d, slot_t a);
        emit(P_COPY, d, a);
    endfunction

    function void add(slot_t d, slot_t a, slot_t b);
        emit(P_ADD, d, a, b);
    endfunction

    function void sub(slot_t d, slot_t a, slot_t b);
        emit(P_SUB, d, a, b);
    endfunction

    function void mul(slot_t d, slot_t a, slot_t b);
        emit(P_MUL, d, a, b);
    endfunction

    function void mac(slot_t d, slot_t a, slot_t b);
        emit(P_MAC, d, a, b);
    endfunction

    function void ntt(slot_t d);
        emit(P_NTT, d);
    endfunction

    function void intt(slot_t d);
        emit(P_INTT, d);
    endfunction

    function void power2round(slot_t t, slot_t t0);
        emit(P_POWER2ROUND, t, 0, t0);
    endfunction

    function void make_hint(slot_t a, slot_t b);
        emit(P_MAKEHINT, 0, a, b, .vsel(V_PLUS_I));
    endfunction

    function void chk_z(slot_t a);
        emit(CHK_Z, 0, a);
    endfunction

    function void chk_low(slot_t a);
        emit(CHK_LOW, 0, a);
    endfunction

    function void chk_ct0(slot_t a);
        emit(CHK_CT0, 0, a);
    endfunction

    // hashing
    function void h_init(int shake);
        emit(H_INIT, .imm(shake));
    endfunction

    function void h_absorb(int addr, int n);
        emit(H_ABSORB, .imm(addr), .len(n));
    endfunction

    function void h_byte(int v, vsel_t s = V_IMM);
        emit(H_BYTE, .imm(v), .vsel(s));
    endfunction

    function void h_nonce(int v, vsel_t s);
        emit(H_NONCE, .imm(v), .vsel(s));
    endfunction

    function void h_w1(slot_t a);
        emit(H_W1, 0, a);
    endfunction

    function void h_trng(int n);
        emit(H_TRNG, .imm(n));
    endfunction

    function void h_finish();
        emit(H_FINISH);
    endfunction

    function void h_squeeze(int addr, int n);
        emit(H_SQUEEZE, .imm(addr), .len(n));
    endfunction

    // samplers
    function void sample_a(slot_t d);
        emit(SAMPLE_A, d);
    endfunction

    function void sample_eta(slot_t d);
        emit(SAMPLE_ETA, d);
    endfunction

    function void sample_mask(slot_t d);
        emit(SAMPLE_MASK, d);
    endfunction

    function void sample_ball(slot_t d);
        emit(SAMPLE_BALL, d);
    endfunction

    // host, flash and byte memory
    function void rx(int addr, int n);
        emit(RX, .imm(addr), .len(n));
    endfunction

    function void tx(int addr, int n);
        emit(TX, .imm(addr), .len(n));
    endfunction

    function void tx_byte(int v);
        emit(TX_BYTE, .imm(v));
    endfunction

    function void tx_pack_t1(slot_t a);
        emit(TX_PACK, 0, a, .imm(0));
    endfunction

    function void tx_pack_z(slot_t a);
        emit(TX_PACK, 0, a, .imm(1));
    endfunction

    function void fl_select();
        emit(FL_SELECT, .imm(1));
    endfunction

    function void fl_deselect();
        emit(FL_SELECT, .imm(0));
    endfunction

    function void fl_byte(int v);
        emit(FL_BYTE, .imm(v));
    endfunction

    function void fl_write(int addr, int n);
        emit(FL_WRITE, .imm(addr), .len(n));
    endfunction

    function void fl_read(int addr, int n);
        emit(FL_READ, .imm(addr), .len(n));
    endfunction

    function void fl_wait();
        emit(FL_WAIT);
    endfunction

    function void bytes_zero(int addr, int n);
        emit(BYTES_ZERO, .imm(addr), .len(n));
    endfunction

    // reject unless bytes[x .. x+n) == bytes[y .. y+n); y must be a multiple of 8
    function void bytes_cmp(int x, int y, int n);
        emit(BYTES_CMP, y / 8, .imm(x), .len(n));
    endfunction

    // control flow
    function void jmp(int t);
        emit(JMP, .target(t));
    endfunction

    function void call(int t);
        emit(CALL, .target(t));
    endfunction

    function void ret();
        emit(RET);
    endfunction

    function void rej_clear();
        emit(REJ_CLEAR);
    endfunction

    function void if_rej(int t);
        emit(IF_REJ, .target(t));
    endfunction

    function void kappa_zero();
        emit(KAPPA_ZERO);
    endfunction

    function void kappa_add(int n);
        emit(KAPPA_ADD, .imm(n));
    endfunction

    function void wait_cmd();
        emit(WAIT_CMD);
    endfunction

    function void if_cmd(byte c, int t);
        emit(IF_CMD, .imm(c), .target(t));
    endfunction

    function void if_nokey(int t);
        emit(IF_NOKEY, .target(t));
    endfunction

    function void set_key(int v);
        emit(SET_KEY, .imm(v));
    endfunction

    function void wait_button(int t_timeout);
        emit(WAIT_BUTTON, .target(t_timeout));
    endfunction

endpackage
