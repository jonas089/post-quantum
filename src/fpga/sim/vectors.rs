//! Reference vectors for the FPGA testbench, computed with the Rust ML-DSA library.
//! `cargo run --release --example fpga_vectors -- <out_dir>` writes one hex byte per line:
//! seed, mu, rnd (inputs) and pk, sig (expected outputs of 'T'/'P' and 'U').
use mldsa::{keygen_from_seed, sign_mu, verify, PublicKey, Signature};
use std::{env, fs, path::Path};

fn write_hex(dir: &Path, name: &str, bytes: &[u8]) {
    let s: String = bytes.iter().map(|b| format!("{b:02x}\n")).collect();
    fs::write(dir.join(name), s).unwrap();
}

fn main() {
    let dir = env::args().nth(1).expect("usage: fpga_vectors <out_dir>");
    let dir = Path::new(&dir);
    fs::create_dir_all(dir).unwrap();

    let seed: [u8; 32] = std::array::from_fn(|i| i as u8);
    let rnd: [u8; 32] = std::array::from_fn(|i| 0xA0 ^ i as u8);
    let (pk, sk) = keygen_from_seed(&seed);
    let mu = pk.mu(b"hello from the testbench", b"");
    let sig = sign_mu(&sk, &mu, &rnd);
    assert!(verify(&pk, b"hello from the testbench", b"", &sig));

    write_hex(dir, "seed.hex", &seed);
    write_hex(dir, "mu.hex", &mu);
    write_hex(dir, "rnd.hex", &rnd);
    write_hex(dir, "pk.hex", &pk.to_bytes());
    write_hex(dir, "sig.hex", &sig.to_bytes());
    assert_eq!(pk.to_bytes().len(), PublicKey::BYTES);
    assert_eq!(sig.to_bytes().len(), Signature::BYTES);
}
