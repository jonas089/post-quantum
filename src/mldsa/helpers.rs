use shake::XofReader;
use crate::{Matrix, Poly, mldsa::arithmetic::field::F, mldsa::constants::{D, ETA, GAMMA1, GAMMA2, K, L, N, Q, TAU}, mldsa::crypto::{shake128_xof, shake256, shake256_xof}};

// field element in [0, q) => signed value in [-(q-1)/2, (q-1)/2]
pub(crate) fn centered(f: F) -> i64 {
    let v = f.value as i64;
    if v > (Q as i64 - 1) / 2 { v - Q as i64 } else { v }
}

// signed value => field element in [0, q), e.g. -1 => q - 1
pub (crate) fn from_i64(x: i64) -> F {
    F::new(x.rem_euclid(Q as i64) as u32, Q)
}

// largest centered absolute coefficient over all polys
pub (crate) fn inf_norm(v: &[Poly]) -> i64 {
    v.iter()
        .flat_map(|poly| poly.values)
        .map(|f| centered(f).abs())
        .max()
        .unwrap()
}

// Decompose (Alg. 36): r = r1 * 2γ2 + r0
// r1 = bucket (0..15) = HighBits, r0 in (-γ2, γ2] = LowBits
pub (crate) fn decompose(f: F) -> (u32, i64) {
    let r_plus = f.value as i64;
    let two_gamma2 = 2 * GAMMA2 as i64;
    let mut r0 = r_plus % two_gamma2;
    if r0 > GAMMA2 as i64 {
        r0 -= two_gamma2;
    }
    if r_plus - r0 == Q as i64 - 1 {
        (0, r0 - 1) // top wraps around to bucket 0
    } else {
        (((r_plus - r0) / two_gamma2) as u32, r0)
    }
}

// ExpandA (Alg. 32)
pub (crate) fn expand_a(p: &[u8; 32]) -> Matrix {
    let mut a_hat = Matrix::empty();
    for r in 0..K{
        for s in 0..L{
            let mut xof = shake128_xof(&[p, &[s as u8], &[r as u8]]);
            a_hat.set(r, s, rej_ntt_poly(&mut xof));
        }
    }
    a_hat
}

// RejBoundedPoly (Alg. 31): coeffs in [-η, η]
pub (crate) fn rej_bounded_poly(p_prime: &[u8; 64], nonce: u16) -> Poly {
    let mut xof = shake256_xof(&[p_prime, &nonce.to_le_bytes()]);
    let mut a = [F::new(0, Q); N];
    let mut j = 0;
    while j < N {
        let mut z = [0u8; 1];
        xof.read(&mut z);
        // each byte = 2 nibbles, low one first
        // CoeffFromHalfByte (Alg. 15), η = 4: nibble b < 9 => 4 - b, else reject
        for b in [z[0] & 0x0F, z[0] >> 4] {
            if b < 9 && j < N {
                a[j] = from_i64(ETA as i64 - b as i64);
                j += 1;
            }
        }
    }
    Poly::from_coeffs(a)
}

// HighBits (Alg. 37): the bucket 0..15
pub (crate) fn high_bits(f: F) -> u32 {
    decompose(f).0
}

// Power2Round (Alg. 35): r = t1 * 2^d + t0 with t0 in (-2^12, 2^12]
pub (crate) fn power2round(f: F) -> (u32, F) {
    let r = f.value as i64;
    let mut r0 = r & ((1 << D) - 1);
    if r0 > 1 << (D - 1) {
        r0 -= 1 << D;
    }
    (((r - r0) >> D) as u32, from_i64(r0))
}

// MakeHint (Alg. 39): does adding z to r change its bucket?
pub (crate) fn make_hint(z: F, r: F) -> bool {
    high_bits(r) != high_bits(r + z)
}

// UseHint (Alg. 40): move the bucket one step towards where r0 points
pub (crate) fn use_hint(h: bool, r: F) -> u32 {
    let (r1, r0) = decompose(r);
    match (h, r0 > 0) {
        (false, _) => r1,
        (true, true) => (r1 + 1) % 16,
        (true, false) => (r1 + 15) % 16,
    }
}

// μ = H(tr ‖ M′, 64) with M′ = 0x00 ‖ len(ctx) ‖ ctx ‖ M
pub (crate) fn compute_mu(tr: &[u8], msg: &[u8], ctx: &[u8]) -> Vec<u8> {
    assert!(ctx.len() <= 255);
    shake256(&[tr, &[0x00, ctx.len() as u8], ctx, msg], 64)
}

// ExpandMask (Alg. 34): 5 polys, coeffs in [-γ1+1, γ1]
// 640 bytes per poly = 256 chunks of 20 bits, chunk b => γ1 - b
pub (crate) fn expand_mask(p_2prime: &[u8], kappa: u16) -> [Poly; L] {
    std::array::from_fn(|r| {
        let v = shake256(&[p_2prime, &(kappa + r as u16).to_le_bytes()], 640);
        let mut a = [F::new(0, Q); N];
        for i in 0..N {
            let mut b: u32 = 0;
            for k in 0..20 {
                let bit = 20 * i + k;
                b |= (((v[bit / 8] >> (bit % 8)) & 1) as u32) << k;
            }
            a[i] = from_i64(GAMMA1 as i64 - b as i64);
        }
        Poly::from_coeffs(a)
    })
}

// w1Encode (Alg. 28): buckets 0..15, 4 bits each, 2 per byte => 768 bytes
pub (crate) fn w1_encode(w1: &[[u32; N]; K]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(K * N / 2);
    for poly in w1 {
        for pair in poly.chunks(2) {
            bytes.push((pair[0] | pair[1] << 4) as u8);
        }
    }
    bytes
}

// SampleInBall (Alg. 29): exactly 49 coeffs +-1, rest 0
pub (crate) fn sample_in_ball(c_tilde: &[u8]) -> Poly {
    let mut xof = shake256_xof(&[c_tilde]);
    let mut s = [0u8; 8];
    xof.read(&mut s);
    let signs = u64::from_le_bytes(s);
    let mut c = [F::new(0, Q); N];
    for i in (N - TAU)..N {
        let mut j = [0u8; 1];
        loop {
            xof.read(&mut j);
            if (j[0] as usize) <= i {
                break;
            }
        }
        let j = j[0] as usize;
        c[i] = c[j];
        c[j] = if (signs >> (i + TAU - N)) & 1 == 1 { from_i64(-1) } else { from_i64(1) };
    }
    Poly::from_coeffs(c)
}

pub (crate) fn rej_ntt_poly(xof: &mut impl XofReader) -> Poly {
    let mut a = [F::new(0, Q); N];
    let mut j = 0;
    while j < N {
        let mut b = [0u8; 3];
        xof.read(&mut b);

        // CoeffFromThreeBytes (Alg. 14): 3 bytes → 23-bit number, little-endian
        let b2 = (b[2] & 0x7F) as u32;            // drop the top bit: 24 → 23 bits
        let z = b[0] as u32 | (b[1] as u32) << 8 | b2 << 16;

        if z < Q {                                // 23 bits go up to 8388607, q = 8380417
            a[j] = F::new(z, Q);
            j += 1;
        }                                         // else: rejected, read next 3 bytes
    }
    Poly::from_values(a)
}