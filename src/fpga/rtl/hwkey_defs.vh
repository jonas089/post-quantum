// Shared constants for the ML-DSA hardware key (included by mldsa_engine.v and hwkey.v).

// ---- engine ops (one polynomial / hash / UART job each) ----
localparam [5:0]
    E_ZERO   = 6'd1,   // d = 0
    E_COPY   = 6'd2,   // d = a
    E_ADD    = 6'd3,   // d = a + b
    E_SUB    = 6'd4,   // d = a - b
    E_MUL    = 6'd5,   // d = a .* b            (NTT domain)
    E_MAC    = 6'd6,   // d += a .* b           (NTT domain)
    E_NTT    = 6'd7,   // d = NTT(d)
    E_INTT   = 6'd8,   // d = NTT^-1(d)
    E_NORM   = 6'd9,   // rej |= ||a||inf >= gamma1 - beta
    E_LOWCHK = 6'd10,  // rej |= ||LowBits(a)||inf >= gamma2 - beta
    E_HINIT  = 6'd11,  // new SHAKE (imm: 1 = SHAKE256, 0 = SHAKE128)
    E_HABS   = 6'd12,  // absorb bytes[imm .. imm+len)
    E_HIMM   = 6'd13,  // absorb low byte of value
    E_HIMMH  = 6'd14,  // absorb high byte of value
    E_HW1    = 6'd15,  // absorb w1Encode(a)  (128 bytes)
    E_HTRNG  = 6'd16,  // absorb imm bytes from the TRNG
    E_HFIN   = 6'd17,  // pad + permute
    E_HSQ    = 6'd18,  // squeeze into bytes[imm .. imm+len)
    E_REJA   = 6'd19,  // d = RejNTTPoly(squeeze)
    E_ETA    = 6'd20,  // d = RejBoundedPoly(squeeze)
    E_MASK   = 6'd21,  // d = ExpandMask poly (squeeze 640 bytes)
    E_BALL   = 6'd22,  // d = SampleInBall(squeeze), d must be zero
    E_RX     = 6'd23,  // UART -> bytes[imm .. imm+len)
    E_TX     = 6'd24,  // bytes[imm .. imm+len) -> UART
    E_TXIMM  = 6'd25,  // send low byte of imm
    E_TXPOLY = 6'd26,  // send a as 256 x u32 LE
    E_P2R    = 6'd27,  // Power2Round: d = t1 (in place), b = t0
    E_NORM2  = 6'd28,  // rej |= ||a||inf >= gamma2
    E_HINT   = 6'd29,  // hints where HighBits(a) != HighBits(b) -> bytes[B_HINT..]; imm = poly index
    E_BZERO  = 6'd30,  // bytes[imm .. imm+len) = 0
    E_TXPACK = 6'd31,  // send a bit-packed: imm 0 = 10-bit t1, imm 1 = 20-bit gamma1 - z
    // flash (SPI) and byte compare; codes >= 48 are engine ops too
    E_FCS    = 6'd48,  // flash chip select: imm 1 = select, 0 = deselect
    E_FXI    = 6'd49,  // SPI send low byte of imm
    E_FTX    = 6'd50,  // SPI send bytes[imm .. imm+len)
    E_FRX    = 6'd51,  // SPI receive into bytes[imm .. imm+len)
    E_FWAIT  = 6'd52,  // poll the flash status register until write/erase is done
    E_BCMP   = 6'd53;  // rej |= bytes[imm .. imm+len) != bytes[8*a .. 8*a+len)

// ---- sequencer control ops ----
localparam [5:0]
    C_JMP      = 6'd32, // pc = imm
    C_SETI     = 6'd33, // i = imm
    C_SETJ     = 6'd34, // j = imm
    C_LOOPI    = 6'd35, // if (++i < len) pc = imm
    C_LOOPJ    = 6'd36, // if (++j < len) pc = imm
    C_CLRREJ   = 6'd37, // rej = 0
    C_BRREJ    = 6'd38, // if (rej) pc = imm
    C_KAPPA0   = 6'd39, // kappa = 0
    C_KAPPAADD = 6'd40, // kappa += imm
    C_WAITCMD  = 6'd41, // wait for a command byte and dispatch
    C_BRNOKEY  = 6'd42, // if (!key_valid) pc = imm
    C_SETKEY   = 6'd43, // key_valid = imm[0]
    C_WAITBTN  = 6'd44, // wait for a button press; on timeout pc = imm
    C_SETRET   = 6'd45, // ret = imm
    C_RET      = 6'd46; // pc = ret

// ---- byte memory map ----
localparam [8:0]
    B_XI    = 9'h000,  // 32  seed xi / host entropy
    B_RHO   = 9'h020,  // 32  rho          (keygen squeezes rho|rho'|K = 128 bytes here)
    B_RHOP  = 9'h040,  // 64  rho'
    B_K     = 9'h080,  // 32  K
    B_MU    = 9'h0A0,  // 64  mu
    B_RND   = 9'h0E0,  // 32  rnd
    B_RHOPP = 9'h100,  // 64  rho''
    B_CT    = 9'h140,  // 48  c~
    B_HINT  = 9'h170;  // 61  HintBitPack: 55 positions + 6 counts

// ---- polynomial slots ----
localparam [5:0]
    P_S1H = 6'd0,   // 5  NTT(s1)
    P_S2H = 6'd5,   // 6  NTT(s2)
    P_T   = 6'd11,  // 6  t
    P_Y   = 6'd17,  // 5  y
    P_YH  = 6'd22,  // 5  NTT(y), then z
    P_W   = 6'd27,  // 6  w, then w - c*s2
    P_C   = 6'd33,  // 1  NTT(c)
    P_AT  = 6'd34,  // 1  one entry of A
    P_TMP = 6'd35,  // 1  scratch
    P_TMP2= 6'd36,  // 1  scratch
    P_T0H = 6'd37;  // 6  NTT(t0)

// ---- status bytes sent to the host ----
localparam [7:0]
    ST_OK     = 8'h00,
    ST_NOKEY  = 8'h01,
    ST_DENIED = 8'h02,
    ST_BADCMD = 8'h03,
    ST_FLASH  = 8'h04;   // key generated but writing it to flash failed

// ---- flash: the key record (xi || SHAKE256(xi)[0:16]) lives in the last 64 KB sector of
// the 4 MB flash, above the bitstream
localparam [7:0] F_SECTOR = 8'h3F;
