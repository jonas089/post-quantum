use shake::{ExtendableOutput, Shake128, Shake256, Update, XofReader};

pub fn shake256(data: &[&[u8]], draw: usize) -> Vec<u8> {
    let mut hasher = Shake256::default();
    for d in data {
        hasher.update(d); // several pieces = hashing their concatenation
    }
    let mut out = vec![0u8; draw];
    hasher.finalize_xof().read(&mut out);
    out
}

pub fn shake256_xof(data: &[&[u8]]) -> impl XofReader + use<> {
    let mut hasher = Shake256::default();
    for d in data {
        hasher.update(d);
    }
    hasher.finalize_xof()
}

pub fn shake128_xof(data: &[&[u8]]) -> impl XofReader + use<> {
    let mut hasher = Shake128::default();
    for d in data {
        hasher.update(d);
    }
    hasher.finalize_xof()
}