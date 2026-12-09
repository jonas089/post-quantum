mod mldsa;
use getrandom::fill as randomize;
use crate::{mldsa::arithmetic::{field::F, ntt::{intt, mldsa_zetas, ntt}}, mldsa::constants::{BETA, GAMMA1, GAMMA2, K, L, N, Q}, mldsa::crypto::{shake256}, mldsa::helpers::{compute_mu, decompose, expand_a, expand_mask, inf_norm, rej_bounded_poly, sample_in_ball, serialize_pk, w1_encode}};

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum NttForm{
    VALUE,
    COEFF
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Poly{
    values: [F;N],
    form: NttForm
}
impl Poly{
    pub fn from_values(values: [F;N]) -> Self{
        Poly{ values, form: NttForm::VALUE}
    }
    pub fn from_coeffs(coeffs: [F;N]) -> Self{
        Poly { values: coeffs, form: NttForm::COEFF}
    }
    pub fn ntt(&self) -> Self{
        assert_eq!(self.form, NttForm::COEFF);
        // coeff => value form
        Poly{
            values: ntt(self.values, &mldsa_zetas()),
            form: NttForm::VALUE
        }
    }
    pub fn intt(&self) -> Self{
        assert_eq!(self.form, NttForm::VALUE);
        // value => coeff form
        Poly{
            values: intt(self.values, &mldsa_zetas()),
            form: NttForm::COEFF
        }
    }
    pub fn add(&self, rhs: Poly) -> Self{
        assert_eq!(self.form, rhs.form);
        // perform addition and return new poly in value form
        let mut values = self.values;
        for (i, _) in self.values.into_iter().enumerate(){
            values[i] = values[i] + rhs.values[i]
        };
        match self.form{
            NttForm::COEFF => Poly::from_coeffs(values),
            NttForm::VALUE => Poly::from_values(values)
        }
    }
    pub fn sub(&self, rhs: Poly) -> Self{
        assert_eq!(self.form, rhs.form);
        let mut values = self.values;
        for (i, _) in self.values.into_iter().enumerate(){
            values[i] = values[i] - rhs.values[i]
        };
        match self.form{
            NttForm::COEFF => Poly::from_coeffs(values),
            NttForm::VALUE => Poly::from_values(values)
        }
    }
    pub fn mul(&self, rhs: Poly) -> Self{
        assert_eq!(self.form, rhs.form);
        assert_eq!(self.form, NttForm::VALUE);
        let mut values = self.values;
        for (i, _) in self.values.into_iter().enumerate(){
            values[i] = values[i] * rhs.values[i]
        };
        Poly::from_values(values)
    }
}

pub struct Matrix {
    data: [[Poly; L]; K],
}

impl Matrix {
    pub fn empty() -> Self {
        Matrix { data: [[Poly::from_coeffs([F::new(0, Q); N]); L]; K] }
    }
    pub fn get(&self, i: usize, j: usize) -> &Poly {
        &self.data[i][j]
    }
    pub fn get_row(&self, i: usize) -> &[Poly; L] {
        &self.data[i] // reference, no copy
    }
    pub fn set(&mut self, i: usize, j: usize, poly: Poly) {
        self.data[i][j] = poly;
    }
    // Â (value form) · v̂ (value form) → K polys in value form
    pub fn mul_vec(&self, v: &[Poly; L]) -> [Poly; K] {
        let mut out = [Poly::from_values([F::new(0, Q); N]); K];
        for i in 0..K {
            // w[i] = A[i][0]·v[0] + A[i][1]·v[1] + ... + A[i][4]·v[4]
            let mut acc = self.data[i][0].mul(v[0]);
            for j in 1..L {
                acc = acc.add(self.data[i][j].mul(v[j]));
            }
            out[i] = acc;
        }
        out
    }
}

// ================= raw ML-DSA-65 (no compression, no encoding) =================

pub struct PublicKey {
    p: [u8; 32],
    t: [Poly; K],
}

pub struct SecretKey {
    p: [u8; 32],
    k_seed: [u8; 32],
    tr: Vec<u8>,
    s1: [Poly; L],
    s2: [Poly; K],
}

pub struct Signature {
    c_tilde: Vec<u8>,
    z: [Poly; L],
}

pub fn keygen() -> (PublicKey, SecretKey) {
    let mut seed = [0u8;32];
    randomize(&mut seed).unwrap();

    let h = shake256(&[&seed, &[K as u8], &[L as u8]], 128);
    let p: [u8; 32] = h[0..32].try_into().unwrap();
    let p_prime: [u8; 64] = h[32..96].try_into().unwrap();
    let k_seed: [u8; 32] = h[96..128].try_into().unwrap();
    // generate a matrix of polynomials in value representation
    let a_hat = expand_a(&p);
    // s1 has l polynomials and s2 has k (5, 6 in ML-DSA-65)
    let s1: [Poly; L] = std::array::from_fn(|r| rej_bounded_poly(&p_prime, r as u16));
    let s2: [Poly; K] = std::array::from_fn(|r| rej_bounded_poly(&p_prime, (r + L) as u16));
    // => compute t = A*s1 + s2
    let s1_hat = s1.map(|poly| poly.ntt());
    let as1 = a_hat.mul_vec(&s1_hat);
    let t: [Poly; K] = std::array::from_fn(|i| as1[i].intt().add(s2[i]));
    let tr = shake256(&[&serialize_pk(&p, &t)], 64);
    (PublicKey { p, t }, SecretKey { p, k_seed, tr, s1, s2 })
}

pub fn sign(sk: &SecretKey, msg: &[u8], ctx: &[u8]) -> Signature {
    let a_hat = expand_a(&sk.p);
    let s1_hat = sk.s1.map(|poly| poly.ntt());
    let s2_hat = sk.s2.map(|poly| poly.ntt());
    let mu = compute_mu(&sk.tr, msg, ctx);
    let mut rnd = [0u8; 32];
    randomize(&mut rnd).unwrap();
    let p_2prime = shake256(&[&sk.k_seed, &rnd, &mu], 64);
    let mut kappa: u16 = 0;
    // rejection loop: repeat until both checks pass (~5 times on average for ML-DSA-65)
    loop {
        let y = expand_mask(&p_2prime, kappa);
        kappa += L as u16;
        // y to NTT => normal matrix x vector => back to normal form. Result: 6 polynomials
        let y_hat = y.map(|poly| poly.ntt());
        let w = a_hat.mul_vec(&y_hat).map(|poly| poly.intt());
        // pack w1 into bytes (4 bits per coeff), hash with μ => 48-byte commitment hash
        let c_tilde = shake256(&[&mu, &w1_encode(&w)], 48);
        // turn the hash into a polynomial with exactly 49 coefficients +-1, then NTT form
        let c_hat = sample_in_ball(&c_tilde).ntt();
        // multiply c into each of the 5 polynomials of s1 (element-wise in NTT form), then back to normal form
        let cs1 = s1_hat.map(|poly| c_hat.mul(poly).intt());
        // same for the 6 polynomials of s2
        let cs2 = s2_hat.map(|poly| c_hat.mul(poly).intt());
        // add coefficient by coefficient z = y + c*s1
        let z: [Poly; L] = std::array::from_fn(|i| y[i].add(cs1[i]));
        // subtract coefficient by coefficient w - c*s2
        let w_cs2: [Poly; K] = std::array::from_fn(|i| w[i].sub(cs2[i]));
        // CHECK 1: largest coefficient of z must be < 524092 (γ1 − β)
        if inf_norm(&z) >= (GAMMA1 - BETA) as i64 {
            continue;
        }
        // CHECK 2: largest low part of (w-c*s2) must be < 261692 (γ2 − β)
        let low_norm = w_cs2.iter()
            .flat_map(|poly| poly.values)
            .map(|f| decompose(f).1.abs())
            .max()
            .unwrap();
        if low_norm >= (GAMMA2 - BETA) as i64 {
            continue;
        }
        // no packing: signature is the 48 byte hash + z as polys
        return Signature { c_tilde, z };
    }
}

pub fn verify(pk: &PublicKey, msg: &[u8], ctx: &[u8], sig: &Signature) -> bool {
    // regenerate A from the seed, same as keygen / signer
    let a_hat = expand_a(&pk.p);
    // verifier doesn't get tr from the signer, rebuild it from pk (same as keygen)
    let tr = shake256(&[&serialize_pk(&pk.p, &pk.t)], 64);
    // same μ as signer
    let mu = compute_mu(&tr, msg, ctx);
    // same c as signer
    let c_hat = sample_in_ball(&sig.c_tilde).ntt();
    // A·z (NTT form)
    let az = a_hat.mul_vec(&sig.z.map(|poly| poly.ntt()));
    // c·t (NTT form)
    let ct = pk.t.map(|poly| c_hat.mul(poly.ntt()));
    // A·z − c·t = A·y − c·s2
    let w_prime: [Poly; K] = std::array::from_fn(|i| az[i].sub(ct[i]).intt());
    // thanks to check 2, these buckets equal the signer's w1 exactly; no hint needed
    // same w1_encode as signer
    let c_tilde_prime = shake256(&[&mu, &w1_encode(&w_prime)], 48);
    // z small and hash matches
    inf_norm(&sig.z) < (GAMMA1 - BETA) as i64
        && sig.c_tilde == c_tilde_prime
}

#[cfg(test)]
mod test{
    use crate::{keygen, sign, verify};
    #[test]
    fn sign_and_verify(){
        let key = keygen();
        let signature = sign(&key.1, b"Hello Quantum", b"");
        assert!(verify(&key.0, b"Hello Quantum", b"", &signature));
    }
}