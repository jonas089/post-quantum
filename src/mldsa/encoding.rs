// FIPS 204 byte encodings (Section 7.1). All bit strings are little-endian:
// coefficient i occupies bits [bits*i, bits*(i+1)) and bit 0 of a byte comes first.
use crate::{Poly, mldsa::arithmetic::field::F, mldsa::constants::{K, N, OMEGA, Q}, mldsa::helpers::{centered, from_i64}};

// SimpleBitPack (Alg. 16): coeffs in [0, 2^bits)
pub(crate) fn simple_bit_pack(w: &[u32; N], bits: usize) -> Vec<u8> {
    let mut out = vec![0u8; N * bits / 8];
    for (i, &v) in w.iter().enumerate() {
        for k in 0..bits {
            let bit = bits * i + k;
            out[bit / 8] |= (((v >> k) & 1) as u8) << (bit % 8);
        }
    }
    out
}

// SimpleBitUnpack (Alg. 18)
pub(crate) fn simple_bit_unpack(bytes: &[u8], bits: usize) -> [u32; N] {
    assert_eq!(bytes.len(), N * bits / 8);
    let mut w = [0u32; N];
    for (i, v) in w.iter_mut().enumerate() {
        for k in 0..bits {
            let bit = bits * i + k;
            *v |= (((bytes[bit / 8] >> (bit % 8)) & 1) as u32) << k;
        }
    }
    w
}

// BitPack (Alg. 17): coeffs in [-a, b], stored as b - w (always non-negative)
pub(crate) fn bit_pack(p: &Poly, a: i64, b: i64) -> Vec<u8> {
    let bits = (64 - ((a + b) as u64).leading_zeros()) as usize;
    let w: [u32; N] = std::array::from_fn(|i| {
        let c = centered(p.values[i]);
        debug_assert!(-a <= c && c <= b);
        (b - c) as u32
    });
    simple_bit_pack(&w, bits)
}

// BitUnpack (Alg. 19): value v => b - v. None if v > a + b (only possible when a + b + 1
// is not a power of two, i.e. for eta-packed secrets: malformed secret key)
pub(crate) fn bit_unpack(bytes: &[u8], a: i64, b: i64) -> Option<Poly> {
    let bits = (64 - ((a + b) as u64).leading_zeros()) as usize;
    let w = simple_bit_unpack(bytes, bits);
    let mut values = [F::new(0, Q); N];
    for i in 0..N {
        if w[i] as i64 > a + b {
            return None;
        }
        values[i] = from_i64(b - w[i] as i64);
    }
    Some(Poly::from_coeffs(values))
}

// HintBitPack (Alg. 20): positions of the 1s, then K running counts => OMEGA + K bytes
pub(crate) fn hint_bit_pack(h: &[[bool; N]; K]) -> Vec<u8> {
    let mut y = vec![0u8; OMEGA + K];
    let mut index = 0;
    for i in 0..K {
        for j in 0..N {
            if h[i][j] {
                y[index] = j as u8;
                index += 1;
            }
        }
        y[OMEGA + i] = index as u8;
    }
    y
}

// HintBitUnpack (Alg. 21), strict: exactly one valid encoding per hint vector
pub(crate) fn hint_bit_unpack(y: &[u8]) -> Option<[[bool; N]; K]> {
    let mut h = [[false; N]; K];
    let mut index = 0usize;
    for i in 0..K {
        let end = y[OMEGA + i] as usize;
        // running counts must not go backwards and must fit in OMEGA
        if end < index || end > OMEGA {
            return None;
        }
        let first = index;
        while index < end {
            // positions inside one poly strictly increasing
            if index > first && y[index - 1] >= y[index] {
                return None;
            }
            h[i][y[index] as usize] = true;
            index += 1;
        }
    }
    // unused position bytes must be zero
    if y[index..OMEGA].iter().any(|&b| b != 0) {
        return None;
    }
    Some(h)
}
