pub const Q: u32 = 8_380_417;
pub const N: usize = 256;
pub const ZETA: u32 = 1753;
pub const K: usize = 6;
pub const L: usize = 5;
pub const ETA: u32 = 4;                 // secret coeffs in [-4, 4]
pub const TAU: usize = 49;              // number of +-1 in c
pub const BETA: u32 = 196;              // TAU * ETA
pub const GAMMA1: u32 = 1 << 19;        // 524_288
pub const GAMMA2: u32 = (Q - 1) / 32;   // 261_888
pub const D: u32 = 13;                  // bits dropped from t (t = t1 * 2^13 + t0)
pub const OMEGA: usize = 55;            // max number of hints
pub const CTILDE_BYTES: usize = 48;     // lambda / 4
pub const PK_BYTES: usize = 32 + K * N * 10 / 8;                                  // 1952
pub const SK_BYTES: usize = 32 + 32 + 64 + (L + K) * N * 4 / 8 + K * N * 13 / 8;  // 4032
pub const SIG_BYTES: usize = CTILDE_BYTES + L * N * 20 / 8 + OMEGA + K;           // 3309
