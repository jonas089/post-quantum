use crate::{mldsa::arithmetic::field::F, mldsa::constants::{N, Q, ZETA}};

pub fn ntt(mut coeffs: [F;N], domain: &[u32]) -> [F;N] {
    assert_eq!(coeffs.len(), N);
    assert_eq!(domain.len(), N);
    let mut len = coeffs.len() / 2;
    let mut k = 0;
    while len >= 1 {
        let mut start = 0;
        while start < coeffs.len() {
            k += 1;
            let w = domain[k];
            for j in start..start + len {
                let a = coeffs[j];
                let b = coeffs[j + len].mul_u32(w);

                coeffs[j] = a + b;
                coeffs[j + len] = a - b;
            }
            start += 2 * len;
        }
        len /= 2;
    }
    coeffs
}

pub fn intt(mut coeffs: [F;N], domain: &[u32]) -> [F;N] {
    assert_eq!(coeffs.len(), N);
    assert_eq!(domain.len(), N);
    let mut k = N;
    let mut len = 1;
    while len < N {
        let mut start = 0;
        while start < N {
            k -= 1;
            let w = Q - domain[k];
            for j in start..start + len {
                let a = coeffs[j];
                let b = coeffs[j + len];
                coeffs[j] = a + b;
                coeffs[j + len] = (a - b).mul_u32(w);
            }
            start += 2 * len;
        }
        len *= 2;
    }
    let n_inv = 8_347_681;
    for coeff in coeffs.iter_mut() {
        *coeff = coeff.mul_u32(n_inv);
    }
    coeffs
}

pub fn pow_mod(base: u32, exp: u32, modulus: u32) -> u32 {
    let mut result = 1u64;
    let mut base = base as u64;
    let modulus = modulus as u64;
    let mut exp = exp;
    while exp > 0 {
        if exp & 1 == 1 {
            result = (result * base) % modulus;
        }
        base = (base * base) % modulus;
        exp >>= 1;
    }
    result as u32
}

fn bit_reverse(x: u8) -> u8 {
    x.reverse_bits()
}

// computed once, then shared (every NTT used to recompute 256 modular powers)
pub fn mldsa_zetas() -> &'static [u32; N] {
    static ZETAS: std::sync::OnceLock<[u32; N]> = std::sync::OnceLock::new();
    ZETAS.get_or_init(|| {
        let mut zetas = [0u32; N];
        for k in 0..N {
            let exponent = bit_reverse(k as u8) as u32;
            zetas[k] = pow_mod(ZETA, exponent, Q);
        }
        zetas
    })
}