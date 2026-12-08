# ML-DSA Post Quantum Signatures
These are my ML-DSA implementation notes from https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.204.pdf.

## Constants

```rust
const Q: i32 = 8_380_417;
const K: usize = 6;
const L: usize = 5;
const ETA: i32 = 4;                 // secret coeffs in [-4, 4]
const D: u32 = 13;                  // bits dropped from t (compression only)
const TAU: usize = 49;
const BETA: i32 = 196;              // TAU * ETA
const GAMMA1: i32 = 1 << 19;        // 524_288
const GAMMA2: i32 = (Q - 1) / 32;   // 261_888
const CTILDE_BYTES: usize = 48;     // lambda / 4
const OMEGA: usize = 55;            // compression only (hint)
type Poly = [i32; 256];             // every coefficient stored in [0, Q)
```

## KeyGen ()

Draw 32 random bytes. => Seed ξ ∈ 𝔹^32

## KeyGen_Internal ()

```
(p, p', K) ∈ 𝔹^32 × 𝔹^64 × 𝔹^32 <= H(ξ ‖ IntegerToBytes(k, 1) ‖ IntegerToBytes(ℓ, 1), 128)
```

SHAKE256, little-endian in, 34 bytes of input, 128 bytes out.

```
p: 32 public // generates matrix A (called ρ in the spec)
p':64 secret // generates s1, s2 (ρ′ in the spec)
K: 32 secret // signing seed
// note: p'' in signing is a different value again (ρ″ in the spec)

k || l // domain seperation
```

```
Â ← ExpandA(p)
```

Generate a matrix of polynomials in value representation:

```
for r in 0..=k-1{
    for s in 0..=l-1{
        seed <= p || IntegerToBytes(s, 1) || IntegerToBytes (r, 1) // local 34 byte seed, NOT the p' from above
        Â[r, s] <= RejNttPoly(seed)
    }
}

/*
RejNTTPoly (Alg. 30) reads SHAKE128 output 3 bytes at a time, makes a 23-bit number, and keeps it only if it's < q. That repeats until 256 values are collected. The values are uniform mod q and already count as NTT form.
*/
```

IntegerToBytes: little-endian 1-byte (Alg. 11)

```
(s1, s2) <= ExpandS(p')
```

ExpandS (Alg. 33):
```
for r in 0..=l-1{
    s1[r] <= RejBoundedPoly(p' || IntegerToBytes(r, 2))
}
for r in 0..=k-1{
    s2[r] <= RejBoundedPoly(p' || IntegerToBytes(r + l, 2))
}
// s1 has l polynomials and s2 has k (5, 6 in ML-DSA-65)
// Here IntegerToBytes is a 2-byte little-endian counter.
// RejBoundedPoly uses SHAKE256 and makes small coefficients in [-4, 4] for η = 4.
```

| Parameter set | η | Secret coeffs |
|---------------|---|---------------|
| ML-DSA-44 | 2 | -2..2 |
| ML-DSA-65 | 4 | -4..4 |
| ML-DSA-87 | 2 | -2..2 |

The core equation:
```
t <= NTT⁻¹(Â ∘ NTT(s1)) + s2 // => compute t = A*s1 + s2
```

Hash the pubkey:
```
tr ← H(serialize(p, t), 64) // any fixed byte form, must cover p and all of t

pk = (p, t)
sk = (p, K, tr, s1, s2)
// no compression, no encoding: keys are plain structs
```

## Signing
Disregarding compression for now.

```
sk => p, K, tr, s1, s2
Â = ExpandA(p);  ŝ1, ŝ2 = NTT of each

// formatted message (Alg. 2), must be built the same way in sign and verify
// 0x00 = pure ML-DSA (HashML-DSA uses 0x01), ctx = context string, max 255 bytes, empty by default
M′ = 0x00 ‖ len(ctx) ‖ ctx ‖ M

μ  = H(tr ‖ M′, 64) // Shake256
p''= H(K ‖ rnd ‖ μ, 64) // Shake256
κ = 0

// rejection loop: repeat until both checks pass (~5 times on average for ML-DSA-65)
loop {
    y = expand_mask(p'', κ)
    κ += L as u16
    w = A * y // y to NTT => normal matrix x vector => back to normal form. Result: 6 polynomials

    // round every coefficient of w: keep only which of the 16 buckets it falls in (0..15)
    w1 = w.map(|poly| poly.map(high_bits))

    // pack w1 into bytes (4 bits per coeff), hash with μ => 48-byte commitment hash
    c_tilde = shake256([mu[..], w1_encode(w1)[..]].concat(), 48)

    // turn the hash into a polynomial with exactly 49 coefficients +-1, then NTT form
    c_hat = ntt(sample_in_ball(c_tilde))

    // multiply c into each of the 5 polynomials of s1 (element-wise in NTT form), then back to normal form
    cs1 = s1_hat.map(|s| ntt_inv(pointwise(c_hat, s)))

    // same for the 6 polynomials of s2
    cs2 = s2_hat.map(|s| ntt_inv(pointwise(c_hat, s)))

    // add coefficient by coefficient z = y + c*s1
    z = vec_add(y, cs1)

    // subtract coefficient by coefficient w - c*s2
    w_cs2 = vec_sub(w, cs2)

    // CHECK 1: largest coefficient of z must be < 524092 (γ1 − β)
    if inf_norm(z) >= GAMMA1 - BETA { continue; }

    // CHECK 2: largest low part of (w-c*s2) must be < 261692 (γ2 − β)
    if max_abs_low_bits(&w_cs2) >= GAMMA2 - BETA { continue; }

    // no packing: signature is the 48 byte hash + z as polys
    return (c_tilde, z);
}
```

## Verify Signature
Disregarding compression for now.

```
pk => p, t

// regenerate A from the seed, same as keygen / signer
a_hat = ExpandA(p)

// verifier doesn't get tr from the signer, rebuild it from pk (same as keygen)
tr = H(serialize(p, t), 64)

// same M′ as signer (same ctx!): 0x00 ‖ len(ctx) ‖ ctx ‖ M
m_prime = [&[0x00, ctx.len() as u8], ctx, msg].concat();

// same μ as signer
mu = shake256(&[&tr[..], &m_prime[..]].concat(), 64);

// same c as signer
c_hat = ntt(sample_in_ball(&sig.c_tilde));

// A·z (NTT form)
az = mat_vec_ntt(&a_hat, &sig.z.map(ntt));

// c·t (NTT form)
ct = t.map(|poly| pointwise(&c_hat, &ntt(poly)));


// A·z − c·t = A·y − c·s2
w_prime = vec_sub_ntt(&az, &ct).map(ntt_inv);

// thanks to check 2, these buckets equal the signer's w1 exactly; no hint needed
w1_prime = w_prime.map(|poly| poly.map(high_bits));

// same w1_encode as signer
c_tilde_prime = shake256(&[&mu[..], &w1_encode(&w1_prime)].concat(), 48);

// z small and hash matches
inf_norm(&sig.z) < GAMMA1 - BETA
    && sig.c_tilde == c_tilde_prime
```

## Compression and Optimizations

All of these are size optimizations, not security.  
The raw sign / verify above stays the core, compression adds on top.

| Part | Raw | Compressed (ML-DSA-65) |
|------|-----|------------------------|
| A | 30 polys (~22 KB) | seed p (32 bytes) |
| t | 6 polys x 23 bits (4416 bytes) | t1: 6 polys x 10 bits (1920 bytes) |
| w1 | 768 bytes | hash c_tilde (48 bytes) |
| z | 5 polys x 32 bits | 20 bits per coeff (3200 bytes) |
| hint | - | positions (61 bytes) |

```
pk = 32 + 1920 = 1952 bytes
sig = 48 + 3200 + 61 = 3309 bytes
```

### A => seed p
```
// pk only stores p, everyone regenerates A
Â = ExpandA(p)
// cost: ExpandA on every sign / verify (cache Â if you can)
```

### w1 => c_tilde
```
// w1 is never sent, only its hash
c_tilde = H(μ ‖ w1_encode(w1), 48)
// c is never sent either, verifier rebuilds it
c = SampleInBall(c_tilde)
```

### t => t1 (the big one)
```
// drop the low 13 bits of every coeff of t
(t1, t0) <= Power2Round(t)
```

PowerTwoRound (Alg. 35):
```
r⁺ ← r mod q // must be in [0,q)
r0 ← r⁺ mod± 2^d // low 13 bits, centered: (-4096, 4096]
return ((r⁺ − r0) / 2^d, r0) // high part, low part

// Applied to all coefficients in t

// t = t1 * 2^13 + t0
// t1 => pk (10 bits per coeff)
// t0 => sk (13 bits per coeff, centered -4095..4096)
// t0 does NOT have to be secret (can be rebuilt from signatures)
```

Problem: verifier only has t1, not t:
```
A·z − c·t1·2^13 = A·y − c·s2 + c·t0
                        ↑        ↑
                    check 2    NEW error, can change buckets
```

Fix: the signer sends a hint marking which coeffs changed bucket because of c·t0

### Sign: add after CHECK 2

```
// NTT of t0, once per key (like ŝ1, ŝ2)
t0_hat = NTT(t0)

// multiply c into each of the 6 polys of t0, back to normal form
ct0 = t0_hat.map(|t| ntt_inv(pointwise(c_hat, t)))

// for every coeff: true if adding -c*t0 to (w - c*s2 + c*t0) changes its bucket. Result: 6x256 true/false values
h = make_hints(vec_neg(ct0), vec_add(w_cs2, ct0))

// CHECK 3: largest coefficient of c*t0 must be < 261888 (γ2)
// hint can only fix +-1 bucket, so c*t0 must stay small
if inf_norm(&ct0) >= GAMMA2 { continue; }

// CHECK 4: total number of true in h must be <= 55 (ω)
// must fit in 61 bytes + limits a forger's power to "fix" buckets
if count_true(&h) > OMEGA { continue; }
```

MakeHint (Alg. 39):
```
make_hint(z, r) = high_bits(r) != high_bits(r + z)
```

### Verify: replace w_prime / w1_prime

```
// multiply each t1 coeff by 2^13 (restores the scale), NTT, times c
ct1 = t1.map(|t| pointwise(c_hat, ntt(t << 13)))

// A·z − c·t1·2^13 = A·y − c·s2 + c·t0
w_approx = vec_sub_ntt(az, ct1).map(ntt_inv)

// move the marked coeffs one bucket back
w1_prime = use_hints(h, w_approx)
```

UseHint (Alg. 40), per coeff:
```
(bucket, low) = decompose(r)
hint false         => bucket
hint true, low > 0 => (bucket + 1) mod 16
hint true, low <= 0 => (bucket - 1) mod 16
```

## Encodings (wire only)

Only needed when keys / signatures leave memory (files, network)  
or to be compatible with FIPS 204 / other implementations / test vectors.  
Encoding = how values are stored as bytes, the math does not change.  
Assumes the compressed version (t1, t0, hint).

Encode pubkey:  
pkEncode (Alg. 22):
```
pk <= p
for i in 0..=k-1{
    pk <= pk ‖ SimpleBitPack(t1[i], 2^(bitlen(q−1)−d) − 1)
}
```

Decode pubkey:  
pkDecode (Alg. 23):
```
(p, z0, ..., zk-1) <= pk // split: 32 bytes, then k chunks of 320 bytes (10 bits x 256)
for i in 0..=k-1{
    t1[i] <= SimpleBitUnpack(z_i, 2^(bitlen(q−1)−d) − 1)
}
// always in range, safe on untrusted input
```

Hash the pubkey:
```
tr ← H(pk, 64) // FIPS: tr is the hash of the encoded pk bytes
```

Encode sk:  
skEncode (Alg. 24):
```
sk ← p ‖ K ‖ tr
for polys in s1{
    BitPack(s1[i], η, η)
}
for polys in s2{
    BitPack(s2[i], η, η)
}
for polys in t0{
    BitPack(t0[i], 2^12 − 1, 2^12)
}

/*
BitPack(w,a,b) packs coefficients in [-a, b] by strong b-w which is non-negative
*/
```

Decode sk:  
skDecode (Alg. 25):
```
(p, K, tr, y0..yl-1, z0..zk-1, w0..wk-1) <= sk // split: 32, 32, 64, l x 128, k x 128, k x 416 bytes
for i in 0..=l-1{
    s1[i] <= BitUnpack(y_i, η, η)
}
for i in 0..=k-1{
    s2[i] <= BitUnpack(z_i, η, η)
}
for i in 0..=k-1{
    t0[i] <= BitUnpack(w_i, 2^12 − 1, 2^12)
}
// malformed sk can give s1, s2 coeffs outside [-η, η] => only decode trusted keys

/*
BitUnpack(v,a,b) reverses BitPack: reads the stored value and returns b - value
*/
```

### Packing

z: coeffs in [-γ1+1, γ1] => exactly 2^20 values => 20 bits each  
store γ1 - z (always non-negative)  
5 polys x 256 x 20 bits = 3200 bytes  
decode: read 20 bits => z = γ1 - value (always in range)

hint: at most 55 trues out of 1536  
store positions (1 byte each, 0..255) + 6 running counts  
55 + 6 = 61 bytes  
decode: HintBitUnpack (Alg. 21) => rebuild 6x256 true/false, reject if malformed (see decoding rules)

sk: s1, s2 coeffs in [-4, 4] => 4 bits each, t0 => 13 bits each  
or just store the 32 byte seed ξ and regenerate everything

### Decoding rules (verify, untrusted input)
* pk length must be 1952, sig length must be 3309 => else reject
* hint running counts must not go backwards and must be <= 55
* hint positions inside one poly must be strictly increasing
* unused hint position bytes must be 0
* otherwise one signature has multiple valid encodings (draft FIPS bug, Appendix D.2)
