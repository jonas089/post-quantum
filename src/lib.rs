mod mldsa;
use getrandom::fill as randomize;
use crate::{
    mldsa::arithmetic::{field::F, ntt::{intt, mldsa_zetas, ntt}},
    mldsa::constants::{BETA, CTILDE_BYTES, D, ETA, GAMMA1, GAMMA2, K, L, N, OMEGA, PK_BYTES, Q, SIG_BYTES, SK_BYTES},
    mldsa::crypto::shake256,
    mldsa::encoding::{bit_pack, bit_unpack, hint_bit_pack, hint_bit_unpack, simple_bit_pack, simple_bit_unpack},
    mldsa::helpers::{compute_mu, decompose, expand_a, expand_mask, high_bits, inf_norm, make_hint, power2round, rej_bounded_poly, sample_in_ball, use_hint, w1_encode},
};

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
            values: ntt(self.values, mldsa_zetas()),
            form: NttForm::VALUE
        }
    }
    pub fn intt(&self) -> Self{
        assert_eq!(self.form, NttForm::VALUE);
        // value => coeff form
        Poly{
            values: intt(self.values, mldsa_zetas()),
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

// ================= ML-DSA-65 (FIPS 204, compressed keys and signatures) =================

const ZERO: Poly = Poly { values: [F { value: 0, q: Q }; N], form: NttForm::COEFF };

fn buckets(w: &[Poly; K]) -> [[u32; N]; K] {
    std::array::from_fn(|i| std::array::from_fn(|j| high_bits(w[i].values[j])))
}

// pk = (ρ, t1). Â and NTT(t1·2^d) are cached: they are needed by every verify.
pub struct PublicKey {
    p: [u8; 32],
    t1: [Poly; K],          // coeffs in [0, 2^10)
    tr: [u8; 64],           // H(pkEncode(pk), 64)
    a_hat: Box<Matrix>,
    t1_hat: [Poly; K],      // NTT(t1 · 2^d)
}

// sk = (ρ, K, tr, s1, s2, t0) plus cached NTT forms and Â, so signing doesn't redo them.
pub struct SecretKey {
    p: [u8; 32],
    k_seed: [u8; 32],
    tr: [u8; 64],
    s1: [Poly; L],
    s2: [Poly; K],
    t0: [Poly; K],          // coeffs in (-2^12, 2^12]
    a_hat: Box<Matrix>,
    s1_hat: [Poly; L],
    s2_hat: [Poly; K],
    t0_hat: [Poly; K],
}

pub struct Signature {
    c_tilde: [u8; CTILDE_BYTES],
    z: [Poly; L],
    h: [[bool; N]; K],      // at most ω = 55 set
}

impl PublicKey {
    pub const BYTES: usize = PK_BYTES;

    fn new(p: [u8; 32], t1: [Poly; K]) -> Self {
        let scale = F::new(1 << D, Q);
        let t1_hat = t1.map(|poly| Poly::from_coeffs(poly.values.map(|c| c * scale)).ntt());
        let mut pk = PublicKey { p, t1, tr: [0; 64], a_hat: Box::new(expand_a(&p)), t1_hat };
        pk.tr = shake256(&[&pk.to_bytes()], 64).try_into().unwrap();
        pk
    }
    // pkEncode (Alg. 22): ρ ‖ SimpleBitPack(t1[i], 10 bits)
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut b = self.p.to_vec();
        for poly in &self.t1 {
            b.extend(simple_bit_pack(&poly.values.map(|c| c.value), 10));
        }
        b
    }
    // pkDecode (Alg. 23): every 10-bit value is a valid t1 coeff, so only the length can be wrong
    pub fn from_bytes(b: &[u8]) -> Option<Self> {
        if b.len() != PK_BYTES { return None; }
        let t1 = std::array::from_fn(|i| {
            let w = simple_bit_unpack(&b[32 + i * 320..32 + (i + 1) * 320], 10);
            Poly::from_coeffs(w.map(|v| F::new(v, Q)))
        });
        Some(PublicKey::new(b[..32].try_into().unwrap(), t1))
    }
    // μ = H(tr ‖ 0 ‖ |ctx| ‖ ctx ‖ msg, 64): what a signer (e.g. the FPGA key) signs
    pub fn mu(&self, msg: &[u8], ctx: &[u8]) -> Vec<u8> {
        compute_mu(&self.tr, msg, ctx)
    }
}

impl SecretKey {
    pub const BYTES: usize = SK_BYTES;

    fn new(p: [u8; 32], k_seed: [u8; 32], tr: [u8; 64], s1: [Poly; L], s2: [Poly; K], t0: [Poly; K]) -> Self {
        SecretKey {
            p, k_seed, tr, s1, s2, t0,
            a_hat: Box::new(expand_a(&p)),
            s1_hat: s1.map(|poly| poly.ntt()),
            s2_hat: s2.map(|poly| poly.ntt()),
            t0_hat: t0.map(|poly| poly.ntt()),
        }
    }
    // skEncode (Alg. 24): ρ ‖ K ‖ tr ‖ s1 (4 bits) ‖ s2 (4 bits) ‖ t0 (13 bits)
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut b = [&self.p[..], &self.k_seed, &self.tr].concat();
        for poly in self.s1.iter().chain(&self.s2) {
            b.extend(bit_pack(poly, ETA as i64, ETA as i64));
        }
        for poly in &self.t0 {
            b.extend(bit_pack(poly, (1 << (D - 1)) - 1, 1 << (D - 1)));
        }
        b
    }
    // skDecode (Alg. 25), rejecting s1/s2 coeffs outside [-η, η]
    pub fn from_bytes(b: &[u8]) -> Option<Self> {
        if b.len() != SK_BYTES { return None; }
        let eta = ETA as i64;
        let mut off = 128;
        let mut next = |len: usize| { let s = &b[off..off + len]; off += len; s };
        let mut s1 = [ZERO; L];
        let mut s2 = [ZERO; K];
        let mut t0 = [ZERO; K];
        for p in s1.iter_mut() { *p = bit_unpack(next(128), eta, eta)?; }
        for p in s2.iter_mut() { *p = bit_unpack(next(128), eta, eta)?; }
        for p in t0.iter_mut() { *p = bit_unpack(next(416), (1 << (D - 1)) - 1, 1 << (D - 1))?; }
        Some(SecretKey::new(
            b[..32].try_into().unwrap(), b[32..64].try_into().unwrap(), b[64..128].try_into().unwrap(),
            s1, s2, t0))
    }
}

impl Signature {
    pub const BYTES: usize = SIG_BYTES;

    // sigEncode (Alg. 26): c̃ ‖ BitPack(z[i], γ1−1, γ1) (20 bits) ‖ HintBitPack(h)
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut b = self.c_tilde.to_vec();
        for poly in &self.z {
            b.extend(bit_pack(poly, GAMMA1 as i64 - 1, GAMMA1 as i64));
        }
        b.extend(hint_bit_pack(&self.h));
        b
    }
    // sigDecode (Alg. 27): None on wrong length or a malformed hint
    pub fn from_bytes(b: &[u8]) -> Option<Self> {
        if b.len() != SIG_BYTES { return None; }
        let z_bytes = &b[CTILDE_BYTES..CTILDE_BYTES + L * 640];
        let mut z = [ZERO; L];
        for (i, p) in z.iter_mut().enumerate() {
            *p = bit_unpack(&z_bytes[i * 640..(i + 1) * 640], GAMMA1 as i64 - 1, GAMMA1 as i64)?;
        }
        let h = hint_bit_unpack(&b[CTILDE_BYTES + L * 640..])?;
        Some(Signature { c_tilde: b[..CTILDE_BYTES].try_into().unwrap(), z, h })
    }
}

pub fn keygen() -> (PublicKey, SecretKey) {
    let mut seed = [0u8;32];
    randomize(&mut seed).unwrap();
    keygen_from_seed(&seed)
}

// ML-DSA.KeyGen_internal (Alg. 6): deterministic keygen from a 32-byte seed ξ
pub fn keygen_from_seed(seed: &[u8; 32]) -> (PublicKey, SecretKey) {
    let h = shake256(&[seed, &[K as u8], &[L as u8]], 128);
    let p: [u8; 32] = h[0..32].try_into().unwrap();
    let p_prime: [u8; 64] = h[32..96].try_into().unwrap();
    let k_seed: [u8; 32] = h[96..128].try_into().unwrap();
    // generate a matrix of polynomials in value representation
    let a_hat = expand_a(&p);
    // s1 has l polynomials and s2 has k (5, 6 in ML-DSA-65)
    let s1: [Poly; L] = std::array::from_fn(|r| rej_bounded_poly(&p_prime, r as u16));
    let s2: [Poly; K] = std::array::from_fn(|r| rej_bounded_poly(&p_prime, (r + L) as u16));
    // => compute t = A*s1 + s2
    let as1 = a_hat.mul_vec(&s1.map(|poly| poly.ntt()));
    let t: [Poly; K] = std::array::from_fn(|i| as1[i].intt().add(s2[i]));
    // compression: t = t1 * 2^13 + t0, only t1 goes into the public key
    let t1 = t.map(|poly| Poly::from_coeffs(poly.values.map(|c| F::new(power2round(c).0, Q))));
    let t0 = t.map(|poly| Poly::from_coeffs(poly.values.map(|c| power2round(c).1)));
    let pk = PublicKey::new(p, t1);
    let sk = SecretKey::new(p, k_seed, pk.tr, s1, s2, t0);
    (pk, sk)
}

// ML-DSA.Sign (Alg. 2), hedged: fresh randomness per signature
pub fn sign(sk: &SecretKey, msg: &[u8], ctx: &[u8]) -> Signature {
    let mut rnd = [0u8; 32];
    randomize(&mut rnd).unwrap();
    sign_with_rnd(sk, msg, ctx, &rnd)
}

// ML-DSA.Sign with explicit rnd (all zero = the deterministic variant)
pub fn sign_with_rnd(sk: &SecretKey, msg: &[u8], ctx: &[u8], rnd: &[u8; 32]) -> Signature {
    sign_mu(sk, &compute_mu(&sk.tr, msg, ctx), rnd)
}

// ML-DSA.Sign_internal (Alg. 7) from a precomputed message representative μ
// (this is the part the FPGA key does; μ comes from PublicKey::mu)
pub fn sign_mu(sk: &SecretKey, mu: &[u8], rnd: &[u8; 32]) -> Signature {
    let a_hat = &sk.a_hat;
    let p_2prime = shake256(&[&sk.k_seed, rnd, mu], 64);
    let mut kappa: u16 = 0;
    // rejection loop: repeat until all four checks pass (~5 times on average for ML-DSA-65)
    loop {
        let y = expand_mask(&p_2prime, kappa);
        kappa += L as u16;
        // y to NTT => normal matrix x vector => back to normal form. Result: 6 polynomials
        let w = a_hat.mul_vec(&y.map(|poly| poly.ntt())).map(|poly| poly.intt());
        // pack w1 into bytes (4 bits per coeff), hash with μ => 48-byte commitment hash
        let c_tilde: [u8; CTILDE_BYTES] = shake256(&[mu, &w1_encode(&buckets(&w))], CTILDE_BYTES).try_into().unwrap();
        // turn the hash into a polynomial with exactly 49 coefficients +-1, then NTT form
        let c_hat = sample_in_ball(&c_tilde).ntt();
        // z = y + c*s1
        let z: [Poly; L] = std::array::from_fn(|i| y[i].add(c_hat.mul(sk.s1_hat[i]).intt()));
        // CHECK 1: largest coefficient of z must be < 524092 (γ1 − β)
        if inf_norm(&z) >= (GAMMA1 - BETA) as i64 {
            continue;
        }
        // w - c*s2
        let w_cs2: [Poly; K] = std::array::from_fn(|i| w[i].sub(c_hat.mul(sk.s2_hat[i]).intt()));
        // CHECK 2: largest low part of (w-c*s2) must be < 261692 (γ2 − β)
        let low_norm = w_cs2.iter()
            .flat_map(|poly| poly.values)
            .map(|f| decompose(f).1.abs())
            .max()
            .unwrap();
        if low_norm >= (GAMMA2 - BETA) as i64 {
            continue;
        }
        // c*t0: the error the verifier sees because it only has t1
        let ct0: [Poly; K] = std::array::from_fn(|i| c_hat.mul(sk.t0_hat[i]).intt());
        // CHECK 3: largest coefficient of c*t0 must be < 261888 (γ2)
        if inf_norm(&ct0) >= GAMMA2 as i64 {
            continue;
        }
        // hint: which buckets does c*t0 push over the edge?  MakeHint(−ct0, w − cs2 + ct0)
        let h: [[bool; N]; K] = std::array::from_fn(|i| {
            let r = w_cs2[i].add(ct0[i]);
            std::array::from_fn(|j| make_hint(F::new(0, Q) - ct0[i].values[j], r.values[j]))
        });
        // CHECK 4: at most ω = 55 hints
        if h.iter().flatten().filter(|&&b| b).count() > OMEGA {
            continue;
        }
        return Signature { c_tilde, z, h };
    }
}

pub fn verify(pk: &PublicKey, msg: &[u8], ctx: &[u8], sig: &Signature) -> bool {
    verify_mu(pk, &pk.mu(msg, ctx), sig)
}

// ML-DSA.Verify_internal (Alg. 8) from μ
pub fn verify_mu(pk: &PublicKey, mu: &[u8], sig: &Signature) -> bool {
    if inf_norm(&sig.z) >= (GAMMA1 - BETA) as i64
        || sig.h.iter().flatten().filter(|&&b| b).count() > OMEGA {
        return false;
    }
    // same c as signer
    let c_hat = sample_in_ball(&sig.c_tilde).ntt();
    // A·z − c·t1·2^13 = A·y − c·s2 + c·t0
    let az = pk.a_hat.mul_vec(&sig.z.map(|poly| poly.ntt()));
    let w_approx: [Poly; K] = std::array::from_fn(|i| az[i].sub(c_hat.mul(pk.t1_hat[i])).intt());
    // move the hinted coeffs one bucket back => exactly the signer's w1
    let w1: [[u32; N]; K] = std::array::from_fn(|i| std::array::from_fn(|j| use_hint(sig.h[i][j], w_approx[i].values[j])));
    let c_tilde_prime = shake256(&[mu, &w1_encode(&w1)], CTILDE_BYTES);
    sig.c_tilde[..] == c_tilde_prime[..]
}

#[cfg(test)]
mod test{
    use crate::{keygen, keygen_from_seed, sign, sign_mu, sign_with_rnd, verify, PublicKey, SecretKey, Signature};
    use crate::mldsa::constants::{OMEGA, K};
    use fips204::ml_dsa_65;
    use fips204::traits::{KeyGen, SerDes, Signer, Verifier};

    #[test]
    fn sign_and_verify(){
        let key = keygen();
        let signature = sign(&key.1, b"Hello Quantum", b"");
        assert!(verify(&key.0, b"Hello Quantum", b"", &signature));
        assert!(!verify(&key.0, b"Hello Quantum!", b"", &signature));
        assert!(!verify(&key.0, b"Hello Quantum", b"ctx", &signature));
    }

    #[test]
    fn sizes(){
        let (pk, sk) = keygen_from_seed(&[1u8; 32]);
        let sig = sign(&sk, b"m", b"");
        assert_eq!((pk.to_bytes().len(), sk.to_bytes().len(), sig.to_bytes().len()), (1952, 4032, 3309));
    }

    #[test]
    fn mu_signing_and_encodings_roundtrip(){
        let (pk, sk) = keygen_from_seed(&[7u8; 32]);
        let pk = PublicKey::from_bytes(&pk.to_bytes()).unwrap();
        let sk = SecretKey::from_bytes(&sk.to_bytes()).unwrap();
        let mu = pk.mu(b"msg", b"");
        let sig = sign_mu(&sk, &mu, &[1u8; 32]);
        let bytes = sig.to_bytes();
        let sig = Signature::from_bytes(&bytes).unwrap();
        assert_eq!(sig.to_bytes(), bytes);
        assert!(verify(&pk, b"msg", b"", &sig));
        assert!(!verify(&pk, b"other", b"", &sig));
    }

    // byte-for-byte equal to an independent FIPS 204 implementation (fips204 crate)
    #[test]
    fn matches_fips204_crate(){
        for n in 0..10u8 {
            let seed = [n.wrapping_mul(37); 32];
            let rnd = [n ^ 0x5A; 32];
            let msg = [n; 33];
            let ctx: &[u8] = if n % 2 == 0 { b"" } else { b"context" };

            let (pk, sk) = keygen_from_seed(&seed);
            let (rpk, rsk) = ml_dsa_65::KG::keygen_from_seed(&seed);
            assert_eq!(pk.to_bytes(), rpk.clone().into_bytes().to_vec(), "pk {n}");
            assert_eq!(sk.to_bytes(), rsk.clone().into_bytes().to_vec(), "sk {n}");

            let sig = sign_with_rnd(&sk, &msg, ctx, &rnd).to_bytes();
            let rsig = rsk.try_sign_with_seed(&rnd, &msg, ctx).unwrap();
            assert_eq!(sig, rsig.to_vec(), "sig {n}");

            // each side verifies the other
            assert!(rpk.verify(&msg, &sig.clone().try_into().unwrap(), ctx));
            assert!(verify(&pk, &msg, ctx, &Signature::from_bytes(&rsig).unwrap()));
        }
    }

    #[test]
    fn rejects_malformed_signatures(){
        let (pk, sk) = keygen_from_seed(&[3u8; 32]);
        let good = sign(&sk, b"m", b"").to_bytes();
        let hint = good.len() - OMEGA - K;
        assert!(Signature::from_bytes(&good[1..]).is_none());          // wrong length
        let mut bad = good.clone();
        bad[hint + OMEGA] = OMEGA as u8 + 1;                            // count > ω
        assert!(Signature::from_bytes(&bad).is_none());
        let mut bad = good.clone();
        bad[hint + OMEGA + K - 1] = 0;                                  // counts go backwards
        if good[hint + OMEGA + K - 1] > 0 { assert!(Signature::from_bytes(&bad).is_none()); }
        let mut bad = good.clone();
        let used = good[hint + OMEGA + K - 1] as usize;
        if used < OMEGA { bad[hint + OMEGA - 1] = 1; assert!(Signature::from_bytes(&bad).is_none()); } // padding != 0
        let mut bad = good.clone();
        bad[0] ^= 1;                                                     // tampered c~
        assert!(!verify(&pk, b"m", b"", &Signature::from_bytes(&bad).unwrap()));
        assert!(PublicKey::from_bytes(&good[..100]).is_none());
    }
}
