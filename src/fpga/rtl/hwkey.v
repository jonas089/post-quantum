// ML-DSA-65 (FIPS 204) hardware key: command handler + microcode for keygen and signing.
// The secret key (rho', K, s1, s2, t0) is generated on the FPGA and never sent out.
// Only the program table prog() below is generated (labels resolved); edit it with care.
//
// UART protocol (host -> FPGA : FPGA -> host). Every reply starts with a status byte:
//   00 ok, 01 no key, 02 not approved (button timeout), 03 unknown command.
//   'I'                 : 01 if a key is loaded, else 00
//   'P'                 : status, pk = pkEncode(rho, t1)            (FIPS 204)   1952 bytes
//   'R' entropy[32]     : press button -> new key from SHAKE256(TRNG || entropy); status
//   'S' mu[64]          : press button -> status, sig = sigEncode(c~, z, h) (FIPS 204) 3309 bytes
//   'W'                 : press button -> erase the key from flash and RAM; status
// The key persists in the configuration flash as xi || SHAKE256(xi)[0:16] (sector F_SECTOR)
// and is regenerated from xi at power-up. 'R' answers 04 if writing the flash failed.
// TEST_MODE only (simulation, never in the bitstream):
//   'T' seed[32]        : keygen from a given seed; status
//   'U' mu[64] rnd[32]  : sign with given rnd, no button; status, sig
//   'B'                 : re-run the power-up sequence (reload the key from flash); no reply
module hwkey #(
    parameter TEST_MODE   = 0,
    parameter BTN_TIMEOUT = 1_000_000_000,  // 10 s to press the button
    parameter RX_TIMEOUT  = 100_000_000     // 1 s between payload bytes
) (
    input  wire        clk,
    input  wire [7:0]  rx_data,
    input  wire        rx_valid,
    output wire [7:0]  tx_data,
    output wire        tx_start,
    input  wire        tx_busy,
    input  wire [7:0]  rnd_data,
    input  wire        rnd_valid,
    input  wire        btn_press,           // one-clock pulse per (debounced) press
    output reg         key_valid = 0,
    output reg         waiting_btn = 0,
    output wire        busy,
    output wire [15:0] key_id,
    output wire        flash_cs_n,
    output wire        flash_sck,
    output wire        flash_mosi,
    input  wire        flash_miso
);
    `include "hwkey_defs.vh"

    // index flags: which loop counter is added to an operand
    localparam [7:0] DI = 8'h01, DJ = 8'h02, AI = 8'h04, BI = 8'h08, BJ = 8'h10,
                     VI = 8'h20, VJ = 8'h40, VK = 8'h80, NO = 8'h00;

    // instruction = {op, d, a, b, imm[15:0], len[7:0], flags[7:0]}
    function [55:0] I(input [5:0] op, input [5:0] d, input [5:0] a, input [5:0] b,
                      input [15:0] imm, input [7:0] len, input [7:0] fl);
        I = {op, d, a, b, imm, len, fl};
    endfunction

    // ---------------------------------------------------------------- program
    // Labels (generated together with the table below)
    localparam [7:0] L_BOOT = 0, L_MAIN = 17, L_BAD = 18, L_NOKEY = 20, L_DENIED = 22, L_INFO = 24, L_INFO_NO = 27, L_PK = 29, L_PK_L = 33, L_ROT = 36, L_TKEY = 45, L_OK = 48, L_KEYGEN = 50, L_S1_L = 57, L_S2_L = 66, L_T_L = 74, L_T_J = 76, L_SAVE = 92, L_SAVE2 = 98, L_FLASHERR = 123, L_ERASE = 125, L_WIPE = 136, L_SIGN = 141, L_TSIGN = 149, L_SIGNCORE = 152, L_REJLOOP = 159, L_Y_L = 161, L_W_L = 172, L_W_J = 174, L_C_L = 187, L_Z_L = 198, L_R_L = 205, L_H_L = 213, L_O_L = 223;

    function [55:0] prog(input [7:0] pc);
        case (pc)
        // ---- boot: load the key record from flash; if intact, regenerate the key from xi
        0  : prog = I(C_SETKEY,   0, 0, 0, 0, 0, NO);  // L_BOOT
        1  : prog = I(C_SETRET,   0, 0, 0, L_MAIN, 0, NO);
        2  : prog = I(E_FCS,      0, 0, 0, 1, 0, NO);
        3  : prog = I(E_FXI,      0, 0, 0, 8'h03, 0, NO);
        4  : prog = I(E_FXI,      0, 0, 0, F_SECTOR, 0, NO);
        5  : prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        6  : prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        7  : prog = I(E_FRX,      0, 0, 0, B_XI, 48, NO);
        8  : prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        9  : prog = I(C_CLRREJ,   0, 0, 0, 0, 0, NO);
        10 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);
        11 : prog = I(E_HABS,     0, 0, 0, B_XI, 32, NO);
        12 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        13 : prog = I(E_HSQ,      0, 0, 0, B_RHOP, 16, NO);
        14 : prog = I(E_BCMP,     0, B_RHOP/8, 0, B_RHO, 16, NO);
        15 : prog = I(C_BRREJ,    0, 0, 0, L_MAIN, 0, NO);
        16 : prog = I(C_JMP,      0, 0, 0, L_KEYGEN, 0, NO);
        // ---- command loop
        17 : prog = I(C_WAITCMD,  0, 0, 0, 0, 0, NO);  // L_MAIN
        18 : prog = I(E_TXIMM,    0, 0, 0, ST_BADCMD, 0, NO);  // L_BAD
        19 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        20 : prog = I(E_TXIMM,    0, 0, 0, ST_NOKEY, 0, NO);  // L_NOKEY
        21 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        22 : prog = I(E_TXIMM,    0, 0, 0, ST_DENIED, 0, NO);  // L_DENIED
        23 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        // ---- 'I': key loaded?
        24 : prog = I(C_BRNOKEY,  0, 0, 0, L_INFO_NO, 0, NO);  // L_INFO
        25 : prog = I(E_TXIMM,    0, 0, 0, 1, 0, NO);
        26 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        27 : prog = I(E_TXIMM,    0, 0, 0, 0, 0, NO);  // L_INFO_NO
        28 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        // ---- 'P': pkEncode = rho || SimpleBitPack(t1[i], 10 bits)
        29 : prog = I(C_BRNOKEY,  0, 0, 0, L_NOKEY, 0, NO);  // L_PK
        30 : prog = I(E_TXIMM,    0, 0, 0, ST_OK, 0, NO);
        31 : prog = I(E_TX,       0, 0, 0, B_RHO, 32, NO);
        32 : prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        33 : prog = I(E_TXPACK,   0, P_T, 0, 0, 0, AI);  // L_PK_L
        34 : prog = I(C_LOOPI,    0, 0, 0, L_PK_L, 6, NO);
        35 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        // ---- 'R': rotate. xi = SHAKE256(TRNG[512] || host entropy[32])
        36 : prog = I(E_RX,       0, 0, 0, B_XI, 32, NO);  // L_ROT
        37 : prog = I(C_WAITBTN,  0, 0, 0, L_DENIED, 0, NO);
        38 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);
        39 : prog = I(E_HTRNG,    0, 0, 0, 512, 0, NO);
        40 : prog = I(E_HABS,     0, 0, 0, B_XI, 32, NO);
        41 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        42 : prog = I(E_HSQ,      0, 0, 0, B_XI, 32, NO);
        43 : prog = I(C_SETRET,   0, 0, 0, L_SAVE, 0, NO);
        44 : prog = I(C_JMP,      0, 0, 0, L_KEYGEN, 0, NO);
        // ---- 'T' (test): xi from host
        45 : prog = I(E_RX,       0, 0, 0, B_XI, 32, NO);  // L_TKEY
        46 : prog = I(C_SETRET,   0, 0, 0, L_OK, 0, NO);
        47 : prog = I(C_JMP,      0, 0, 0, L_KEYGEN, 0, NO);
        48 : prog = I(E_TXIMM,    0, 0, 0, ST_OK, 0, NO);  // L_OK
        49 : prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        // ---- KeyGen: (rho, rho', K) = H(xi || k || l, 128)
        50 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_KEYGEN
        51 : prog = I(E_HABS,     0, 0, 0, B_XI, 32, NO);
        52 : prog = I(E_HIMM,     0, 0, 0, 6, 0, NO);
        53 : prog = I(E_HIMM,     0, 0, 0, 5, 0, NO);
        54 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        55 : prog = I(E_HSQ,      0, 0, 0, B_RHO, 128, NO);
        // ---- s1[i] = RejBoundedPoly(rho', i), stored as NTT(s1[i])
        56 : prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        57 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_S1_L
        58 : prog = I(E_HABS,     0, 0, 0, B_RHOP, 64, NO);
        59 : prog = I(E_HIMM,     0, 0, 0, 0, 0, VI);
        60 : prog = I(E_HIMMH,    0, 0, 0, 0, 0, VI);
        61 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        62 : prog = I(E_ETA,      P_S1H, 0, 0, 0, 0, DI);
        63 : prog = I(E_NTT,      P_S1H, 0, 0, 0, 0, DI);
        64 : prog = I(C_LOOPI,    0, 0, 0, L_S1_L, 5, NO);
        // ---- s2[i] = RejBoundedPoly(rho', 5 + i)
        65 : prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        66 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_S2_L
        67 : prog = I(E_HABS,     0, 0, 0, B_RHOP, 64, NO);
        68 : prog = I(E_HIMM,     0, 0, 0, 5, 0, VI);
        69 : prog = I(E_HIMMH,    0, 0, 0, 5, 0, VI);
        70 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        71 : prog = I(E_ETA,      P_S2H, 0, 0, 0, 0, DI);
        72 : prog = I(C_LOOPI,    0, 0, 0, L_S2_L, 6, NO);
        // ---- t[i] = INTT(sum_j A[i][j] * NTT(s1[j])) + s2[i]; (t1, t0) = Power2Round(t); keep t1, NTT(t0), NTT(s2)
        73 : prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        74 : prog = I(E_ZERO,     P_T, 0, 0, 0, 0, DI);  // L_T_L
        75 : prog = I(C_SETJ,     0, 0, 0, 0, 0, NO);
        76 : prog = I(E_HINIT,    0, 0, 0, 0, 0, NO);  // L_T_J
        77 : prog = I(E_HABS,     0, 0, 0, B_RHO, 32, NO);
        78 : prog = I(E_HIMM,     0, 0, 0, 0, 0, VJ);
        79 : prog = I(E_HIMM,     0, 0, 0, 0, 0, VI);
        80 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        81 : prog = I(E_REJA,     P_AT, 0, 0, 0, 0, NO);
        82 : prog = I(E_MAC,      P_T, P_AT, P_S1H, 0, 0, DI|BJ);
        83 : prog = I(C_LOOPJ,    0, 0, 0, L_T_J, 5, NO);
        84 : prog = I(E_INTT,     P_T, 0, 0, 0, 0, DI);
        85 : prog = I(E_ADD,      P_T, P_T, P_S2H, 0, 0, DI|AI|BI);
        86 : prog = I(E_NTT,      P_S2H, 0, 0, 0, 0, DI);
        87 : prog = I(E_P2R,      P_T, 0, P_T0H, 0, 0, DI|BI);
        88 : prog = I(E_NTT,      P_T0H, 0, 0, 0, 0, DI);
        89 : prog = I(C_LOOPI,    0, 0, 0, L_T_L, 6, NO);
        90 : prog = I(C_SETKEY,   0, 0, 0, 1, 0, NO);
        91 : prog = I(C_RET,      0, 0, 0, 0, 0, NO);
        // ---- save xi || SHAKE256(xi)[0:16] to flash, read it back to check (rho' is no longer needed)
        92 : prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_SAVE
        93 : prog = I(E_HABS,     0, 0, 0, B_XI, 32, NO);
        94 : prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        95 : prog = I(E_HSQ,      0, 0, 0, B_RHOPP, 16, NO);
        96 : prog = I(C_SETRET,   0, 0, 0, L_SAVE2, 0, NO);
        97 : prog = I(C_JMP,      0, 0, 0, L_ERASE, 0, NO);
        98 : prog = I(E_FCS,      0, 0, 0, 1, 0, NO);  // L_SAVE2
        99 : prog = I(E_FXI,      0, 0, 0, 8'h06, 0, NO);
        100: prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        101: prog = I(E_FCS,      0, 0, 0, 1, 0, NO);
        102: prog = I(E_FXI,      0, 0, 0, 8'h02, 0, NO);
        103: prog = I(E_FXI,      0, 0, 0, F_SECTOR, 0, NO);
        104: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        105: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        106: prog = I(E_FTX,      0, 0, 0, B_XI, 32, NO);
        107: prog = I(E_FTX,      0, 0, 0, B_RHOPP, 16, NO);
        108: prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        109: prog = I(E_FWAIT,    0, 0, 0, 0, 0, NO);
        110: prog = I(E_FCS,      0, 0, 0, 1, 0, NO);
        111: prog = I(E_FXI,      0, 0, 0, 8'h03, 0, NO);
        112: prog = I(E_FXI,      0, 0, 0, F_SECTOR, 0, NO);
        113: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        114: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        115: prog = I(E_FRX,      0, 0, 0, B_RHOP, 48, NO);
        116: prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        117: prog = I(C_CLRREJ,   0, 0, 0, 0, 0, NO);
        118: prog = I(E_BCMP,     0, B_XI/8, 0, B_RHOP, 32, NO);
        119: prog = I(E_BCMP,     0, B_RHOPP/8, 0, B_RHOP+32, 16, NO);
        120: prog = I(C_BRREJ,    0, 0, 0, L_FLASHERR, 0, NO);
        121: prog = I(E_TXIMM,    0, 0, 0, ST_OK, 0, NO);
        122: prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        123: prog = I(E_TXIMM,    0, 0, 0, ST_FLASH, 0, NO);  // L_FLASHERR
        124: prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        // ---- erase the key sector (write enable, 64 KB sector erase, wait)
        125: prog = I(E_FCS,      0, 0, 0, 1, 0, NO);  // L_ERASE
        126: prog = I(E_FXI,      0, 0, 0, 8'h06, 0, NO);
        127: prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        128: prog = I(E_FCS,      0, 0, 0, 1, 0, NO);
        129: prog = I(E_FXI,      0, 0, 0, 8'hD8, 0, NO);
        130: prog = I(E_FXI,      0, 0, 0, F_SECTOR, 0, NO);
        131: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        132: prog = I(E_FXI,      0, 0, 0, 0, 0, NO);
        133: prog = I(E_FCS,      0, 0, 0, 0, 0, NO);
        134: prog = I(E_FWAIT,    0, 0, 0, 0, 0, NO);
        135: prog = I(C_RET,      0, 0, 0, 0, 0, NO);
        // ---- 'W': wipe. Button, then erase the flash record and forget the key
        136: prog = I(C_WAITBTN,  0, 0, 0, L_DENIED, 0, NO);  // L_WIPE
        137: prog = I(C_SETKEY,   0, 0, 0, 0, 0, NO);
        138: prog = I(E_BZERO,    0, 0, 0, B_XI, 160, NO);
        139: prog = I(C_SETRET,   0, 0, 0, L_OK, 0, NO);
        140: prog = I(C_JMP,      0, 0, 0, L_ERASE, 0, NO);
        // ---- 'S': sign mu after a button press, rnd from the TRNG
        141: prog = I(E_RX,       0, 0, 0, B_MU, 64, NO);  // L_SIGN
        142: prog = I(C_BRNOKEY,  0, 0, 0, L_NOKEY, 0, NO);
        143: prog = I(C_WAITBTN,  0, 0, 0, L_DENIED, 0, NO);
        144: prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);
        145: prog = I(E_HTRNG,    0, 0, 0, 64, 0, NO);
        146: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        147: prog = I(E_HSQ,      0, 0, 0, B_RND, 32, NO);
        148: prog = I(C_JMP,      0, 0, 0, L_SIGNCORE, 0, NO);
        // ---- 'U' (test): mu and rnd from host
        149: prog = I(E_RX,       0, 0, 0, B_MU, 64, NO);  // L_TSIGN
        150: prog = I(E_RX,       0, 0, 0, B_RND, 32, NO);
        151: prog = I(C_BRNOKEY,  0, 0, 0, L_NOKEY, 0, NO);
        // ---- Sign: rho'' = H(K || rnd || mu, 64)
        152: prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_SIGNCORE
        153: prog = I(E_HABS,     0, 0, 0, B_K, 32, NO);
        154: prog = I(E_HABS,     0, 0, 0, B_RND, 32, NO);
        155: prog = I(E_HABS,     0, 0, 0, B_MU, 64, NO);
        156: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        157: prog = I(E_HSQ,      0, 0, 0, B_RHOPP, 64, NO);
        158: prog = I(C_KAPPA0,   0, 0, 0, 0, 0, NO);
        // ---- rejection loop
        159: prog = I(C_CLRREJ,   0, 0, 0, 0, 0, NO);  // L_REJLOOP
        160: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        // ---- y[i] = ExpandMask(rho'', kappa + i), YH[i] = NTT(y[i])
        161: prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);  // L_Y_L
        162: prog = I(E_HABS,     0, 0, 0, B_RHOPP, 64, NO);
        163: prog = I(E_HIMM,     0, 0, 0, 0, 0, VK|VI);
        164: prog = I(E_HIMMH,    0, 0, 0, 0, 0, VK|VI);
        165: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        166: prog = I(E_MASK,     P_Y, 0, 0, 0, 0, DI);
        167: prog = I(E_COPY,     P_YH, P_Y, 0, 0, 0, DI|AI);
        168: prog = I(E_NTT,      P_YH, 0, 0, 0, 0, DI);
        169: prog = I(C_LOOPI,    0, 0, 0, L_Y_L, 5, NO);
        170: prog = I(C_KAPPAADD, 0, 0, 0, 5, 0, NO);
        // ---- w[i] = INTT(sum_j A[i][j] * YH[j])
        171: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        172: prog = I(E_ZERO,     P_W, 0, 0, 0, 0, DI);  // L_W_L
        173: prog = I(C_SETJ,     0, 0, 0, 0, 0, NO);
        174: prog = I(E_HINIT,    0, 0, 0, 0, 0, NO);  // L_W_J
        175: prog = I(E_HABS,     0, 0, 0, B_RHO, 32, NO);
        176: prog = I(E_HIMM,     0, 0, 0, 0, 0, VJ);
        177: prog = I(E_HIMM,     0, 0, 0, 0, 0, VI);
        178: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        179: prog = I(E_REJA,     P_AT, 0, 0, 0, 0, NO);
        180: prog = I(E_MAC,      P_W, P_AT, P_YH, 0, 0, DI|BJ);
        181: prog = I(C_LOOPJ,    0, 0, 0, L_W_J, 5, NO);
        182: prog = I(E_INTT,     P_W, 0, 0, 0, 0, DI);
        183: prog = I(C_LOOPI,    0, 0, 0, L_W_L, 6, NO);
        // ---- c~ = H(mu || w1Encode(w), 48)
        184: prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);
        185: prog = I(E_HABS,     0, 0, 0, B_MU, 64, NO);
        186: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        187: prog = I(E_HW1,      0, P_W, 0, 0, 0, AI);  // L_C_L
        188: prog = I(C_LOOPI,    0, 0, 0, L_C_L, 6, NO);
        189: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        190: prog = I(E_HSQ,      0, 0, 0, B_CT, 48, NO);
        // ---- C = NTT(SampleInBall(c~))
        191: prog = I(E_HINIT,    0, 0, 0, 1, 0, NO);
        192: prog = I(E_HABS,     0, 0, 0, B_CT, 48, NO);
        193: prog = I(E_HFIN,     0, 0, 0, 0, 0, NO);
        194: prog = I(E_ZERO,     P_C, 0, 0, 0, 0, NO);
        195: prog = I(E_BALL,     P_C, 0, 0, 0, 0, NO);
        196: prog = I(E_NTT,      P_C, 0, 0, 0, 0, NO);
        // ---- check 1: z[i] = y[i] + INTT(C * S1H[i]) (into YH), ||z|| < gamma1 - beta
        197: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        198: prog = I(E_MUL,      P_TMP, P_C, P_S1H, 0, 0, BI);  // L_Z_L
        199: prog = I(E_INTT,     P_TMP, 0, 0, 0, 0, NO);
        200: prog = I(E_ADD,      P_YH, P_Y, P_TMP, 0, 0, DI|AI);
        201: prog = I(E_NORM,     0, P_YH, 0, 0, 0, AI);
        202: prog = I(C_LOOPI,    0, 0, 0, L_Z_L, 5, NO);
        203: prog = I(C_BRREJ,    0, 0, 0, L_REJLOOP, 0, NO);
        // ---- check 2: w[i] -= INTT(C * S2H[i]), ||LowBits|| < gamma2 - beta
        204: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        205: prog = I(E_MUL,      P_TMP, P_C, P_S2H, 0, 0, BI);  // L_R_L
        206: prog = I(E_INTT,     P_TMP, 0, 0, 0, 0, NO);
        207: prog = I(E_SUB,      P_W, P_W, P_TMP, 0, 0, DI|AI);
        208: prog = I(E_LOWCHK,   0, P_W, 0, 0, 0, AI);
        209: prog = I(C_LOOPI,    0, 0, 0, L_R_L, 6, NO);
        210: prog = I(C_BRREJ,    0, 0, 0, L_REJLOOP, 0, NO);
        // ---- checks 3+4: ct0 = INTT(C * T0H[i]), ||ct0|| < gamma2; h = MakeHint(-ct0, w - cs2 + ct0), #h <= omega
        211: prog = I(E_BZERO,    0, 0, 0, B_HINT, 61, NO);
        212: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        213: prog = I(E_MUL,      P_TMP, P_C, P_T0H, 0, 0, BI);  // L_H_L
        214: prog = I(E_INTT,     P_TMP, 0, 0, 0, 0, NO);
        215: prog = I(E_NORM2,    0, P_TMP, 0, 0, 0, NO);
        216: prog = I(E_ADD,      P_TMP2, P_W, P_TMP, 0, 0, AI);
        217: prog = I(E_HINT,     0, P_W, P_TMP2, 0, 0, AI|VI);
        218: prog = I(C_LOOPI,    0, 0, 0, L_H_L, 6, NO);
        219: prog = I(C_BRREJ,    0, 0, 0, L_REJLOOP, 0, NO);
        // ---- sigEncode = c~ || BitPack(z, 20 bits) || HintBitPack(h)
        220: prog = I(E_TXIMM,    0, 0, 0, ST_OK, 0, NO);
        221: prog = I(E_TX,       0, 0, 0, B_CT, 48, NO);
        222: prog = I(C_SETI,     0, 0, 0, 0, 0, NO);
        223: prog = I(E_TXPACK,   0, P_YH, 0, 1, 0, AI);  // L_O_L
        224: prog = I(C_LOOPI,    0, 0, 0, L_O_L, 5, NO);
        225: prog = I(E_TX,       0, 0, 0, B_HINT, 61, NO);
        226: prog = I(C_JMP,      0, 0, 0, L_MAIN, 0, NO);
        default: prog = I(C_JMP, 0, 0, 0, L_MAIN, 0, NO);
        endcase
    endfunction

    // ---------------------------------------------------------------- sequencer
    reg  [7:0]  pc = L_BOOT;
    reg  [7:0]  ret = L_MAIN;
    reg  [2:0]  i = 0, j = 0;
    reg  [15:0] kappa = 0;
    reg  [29:0] btimer = 0;
    reg         waiting = 0;                 // engine op in flight

    wire [55:0] ins = prog(pc);
    wire [5:0]  op  = ins[55:50];
    wire [5:0]  fd  = ins[49:44];
    wire [5:0]  fa  = ins[43:38];
    wire [5:0]  fb  = ins[37:32];
    wire [15:0] fimm = ins[31:16];
    wire [7:0]  flen = ins[15:8];
    wire [7:0]  fl   = ins[7:0];

    wire [15:0] val = fimm + (fl[5] ? i : 0) + (fl[6] ? j : 0) + (fl[7] ? kappa : 0);

    reg        e_start = 0, e_clr = 0;
    reg [5:0]  e_op = 0, e_d = 0, e_a = 0, e_b = 0;
    reg [15:0] e_imm = 0;
    reg [7:0]  e_len = 0;
    wire       e_busy, e_rej, e_abort;

    mldsa_engine #(.RX_TIMEOUT(RX_TIMEOUT)) u_eng (
        .clk(clk), .start(e_start), .op(e_op), .d(e_d), .a(e_a), .b(e_b),
        .imm(e_imm), .len(e_len), .busy(e_busy), .rej(e_rej), .clr_rej(e_clr), .abort(e_abort),
        .rx_data(rx_data), .rx_valid(rx_valid),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy),
        .rnd_data(rnd_data), .rnd_valid(rnd_valid), .key_id(key_id),
        .flash_cs_n(flash_cs_n), .flash_sck(flash_sck), .flash_mosi(flash_mosi), .flash_miso(flash_miso));

    assign busy = waiting;

    always @(posedge clk) begin
        e_start <= 0;
        e_clr   <= 0;
        if (waiting) begin
            if (!e_start && !e_busy) begin
                waiting <= 0;
                pc <= e_abort ? L_MAIN : pc + 1'b1;
            end
        end else if (op < 6'd32 || op >= 6'd48) begin   // engine op
            e_op  <= op;
            e_d   <= fd + (fl[0] ? i : 0) + (fl[1] ? j : 0);
            e_a   <= fa + (fl[2] ? i : 0);
            e_b   <= fb + (fl[3] ? i : 0) + (fl[4] ? j : 0);
            e_imm <= (op == E_HIMMH) ? {8'd0, val[15:8]} : val;
            e_len <= flen;
            e_start <= 1;
            waiting <= 1;
        end else begin
            case (op)
            C_JMP:      pc <= fimm[7:0];
            C_SETI:     begin i <= fimm[2:0]; pc <= pc + 1'b1; end
            C_SETJ:     begin j <= fimm[2:0]; pc <= pc + 1'b1; end
            C_LOOPI:    begin i <= i + 1'b1; pc <= ({5'd0, i} + 1 < flen) ? fimm[7:0] : pc + 1'b1; end
            C_LOOPJ:    begin j <= j + 1'b1; pc <= ({5'd0, j} + 1 < flen) ? fimm[7:0] : pc + 1'b1; end
            C_CLRREJ:   begin e_clr <= 1; pc <= pc + 1'b1; end
            C_BRREJ:    pc <= e_rej ? fimm[7:0] : pc + 1'b1;
            C_KAPPA0:   begin kappa <= 0; pc <= pc + 1'b1; end
            C_KAPPAADD: begin kappa <= kappa + fimm; pc <= pc + 1'b1; end
            C_BRNOKEY:  pc <= key_valid ? pc + 1'b1 : fimm[7:0];
            C_SETKEY:   begin key_valid <= fimm[0]; pc <= pc + 1'b1; end
            C_SETRET:   begin ret <= fimm[7:0]; pc <= pc + 1'b1; end
            C_RET:      pc <= ret;
            C_WAITCMD:  if (rx_valid) begin
                case (rx_data)
                    "I": pc <= L_INFO;
                    "P": pc <= L_PK;
                    "R": pc <= L_ROT;
                    "S": pc <= L_SIGN;
                    "W": pc <= L_WIPE;
                    "B": pc <= TEST_MODE ? L_BOOT  : L_BAD;
                    "T": pc <= TEST_MODE ? L_TKEY  : L_BAD;
                    "U": pc <= TEST_MODE ? L_TSIGN : L_BAD;
                    default: pc <= L_BAD;
                endcase
            end
            C_WAITBTN: begin
                waiting_btn <= 1;
                if (btn_press) begin
                    waiting_btn <= 0; btimer <= 0; pc <= pc + 1'b1;
                end else if (btimer == BTN_TIMEOUT) begin
                    waiting_btn <= 0; btimer <= 0; pc <= fimm[7:0];
                end else
                    btimer <= btimer + 1'b1;
            end
            default:    pc <= L_MAIN;
            endcase
        end
    end
endmodule
