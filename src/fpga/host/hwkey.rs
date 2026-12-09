//! Host client for the Basys 3 ML-DSA-65 hardware key.
//!
//! The secret key is generated on and never leaves the FPGA. This program only ever
//! receives the public key and signatures, and checks them with this crate's `verify`.
//!
//!   cargo run --release --example hwkey                 # demo: rotate, sign, verify, rotate
//!   cargo run --release --example hwkey -- info
//!   cargo run --release --example hwkey -- rotate       # press btnC on the board
//!   cargo run --release --example hwkey -- pubkey [file]
//!   cargo run --release --example hwkey -- sign <message>
//!   cargo run --release --example hwkey -- wipe         # erase the key (press btnC)
//!
//! PORT=/dev/ttyUSBx overrides the serial port (default: the Basys 3 UART, found by USB id).
use mldsa::{verify, PublicKey, Signature};
use std::{
    env,
    fs::{File, OpenOptions},
    io::{Read, Write},
    process::Command,
    time::{Duration, Instant},
};

const BAUD: &str = "1000000";
const APPROVE_TIMEOUT: Duration = Duration::from_secs(15);

pub struct HwKey {
    port: File,
}

impl HwKey {
    pub fn open(path: &str) -> Result<Self, String> {
        // raw 8N1, reads return after 0.1 s without data
        let ok = Command::new("stty")
            .args(["-F", path, BAUD, "raw", "-echo", "min", "0", "time", "1"])
            .status()
            .map_err(|e| e.to_string())?
            .success();
        if !ok {
            return Err(format!("stty failed on {path}"));
        }
        let mut port = OpenOptions::new().read(true).write(true).open(path)
            .map_err(|e| format!("{path}: {e}"))?;
        let mut junk = [0u8; 256];
        while port.read(&mut junk).unwrap_or(0) > 0 {}
        Ok(HwKey { port })
    }

    fn send(&mut self, cmd: u8, payload: &[u8]) -> Result<(), String> {
        let mut msg = vec![cmd];
        msg.extend_from_slice(payload);
        self.port.write_all(&msg).map_err(|e| e.to_string())
    }

    fn recv(&mut self, n: usize, timeout: Duration) -> Result<Vec<u8>, String> {
        let deadline = Instant::now() + timeout;
        let mut buf = vec![0u8; n];
        let mut got = 0;
        while got < n {
            if Instant::now() > deadline {
                return Err(format!("timeout: got {got} of {n} bytes"));
            }
            got += self.port.read(&mut buf[got..]).map_err(|e| e.to_string())?;
        }
        Ok(buf)
    }

    fn status(&mut self, timeout: Duration) -> Result<(), String> {
        match self.recv(1, timeout)?[0] {
            0x00 => Ok(()),
            0x01 => Err("no key on the device (run `rotate` first)".into()),
            0x02 => Err("not approved: button was not pressed in time".into()),
            0x04 => Err("new key is active but could not be saved to flash (lost at power-off)".into()),
            s => Err(format!("device error {s:#04x}")),
        }
    }

    pub fn has_key(&mut self) -> Result<bool, String> {
        self.send(b'I', &[])?;
        Ok(self.recv(1, Duration::from_secs(1))?[0] == 1)
    }

    pub fn public_key(&mut self) -> Result<PublicKey, String> {
        self.send(b'P', &[])?;
        self.status(Duration::from_secs(1))?;
        let bytes = self.recv(PublicKey::BYTES, Duration::from_secs(2))?;
        PublicKey::from_bytes(&bytes).ok_or("malformed public key".into())
    }

    /// Replace the key. The new seed is SHAKE256(on-chip TRNG || host entropy), so neither
    /// side alone determines it. Needs a button press.
    pub fn rotate(&mut self) -> Result<(), String> {
        let mut entropy = [0u8; 32];
        getrandom::fill(&mut entropy).map_err(|e| e.to_string())?;
        self.send(b'R', &entropy)?;
        self.status(APPROVE_TIMEOUT)
    }

    /// Erase the key from the device and its flash. Needs a button press.
    pub fn wipe(&mut self) -> Result<(), String> {
        self.send(b'W', &[])?;
        self.status(APPROVE_TIMEOUT)
    }

    /// Sign `msg`: μ is computed here from the public key, the FPGA signs μ. Needs a button press.
    pub fn sign(&mut self, pk: &PublicKey, msg: &[u8], ctx: &[u8]) -> Result<Signature, String> {
        self.send(b'S', &pk.mu(msg, ctx))?;
        self.status(APPROVE_TIMEOUT)?;
        let bytes = self.recv(Signature::BYTES, Duration::from_secs(2))?;
        Signature::from_bytes(&bytes).ok_or("malformed signature".into())
    }
}

fn key_id(pk: &PublicKey) -> String {
    let b = pk.to_bytes();
    format!("{:02X}{:02X}", b[0], b[1])
}

fn press(what: &str) {
    println!("  -> press the center button (btnC) to approve {what} (LEDs are blinking)");
}

fn demo(key: &mut HwKey) -> Result<(), String> {
    println!("key loaded: {}", key.has_key()?);

    println!("\n[1] rotate key");
    press("the new key");
    key.rotate()?;
    let pk1 = key.public_key()?;
    println!("  new key id {} (shown on the 7-segment display), pk {} bytes", key_id(&pk1), pk1.to_bytes().len());

    println!("\n[2] sign on the FPGA, verify on the host");
    let msg = b"Hello Quantum";
    press("signing");
    let t = Instant::now();
    let sig = key.sign(&pk1, msg, b"")?;
    println!("  signature {} bytes in {:.2?} (incl. button)", sig.to_bytes().len(), t.elapsed());
    let ok = verify(&pk1, msg, b"", &sig);
    let tampered = verify(&pk1, b"Hello Quantum!", b"", &sig);
    println!("  verify(\"Hello Quantum\")  = {ok}");
    println!("  verify(\"Hello Quantum!\") = {tampered}");

    println!("\n[3] rotate again");
    press("the new key");
    key.rotate()?;
    let pk2 = key.public_key()?;
    let old_sig_new_key = verify(&pk2, msg, b"", &sig);
    println!("  key id {} -> {}", key_id(&pk1), key_id(&pk2));
    println!("  old signature under the new key = {old_sig_new_key}");

    if ok && !tampered && !old_sig_new_key && pk1.to_bytes() != pk2.to_bytes() {
        println!("\nALL OK");
        Ok(())
    } else {
        Err("unexpected verification result".into())
    }
}

// The Basys 3 FTDI chip has two interfaces: if00 = JTAG, if01 = UART. The ttyUSB number
// changes when the board re-enumerates, the by-id name does not.
fn find_port() -> Result<String, String> {
    std::fs::read_dir("/dev/serial/by-id")
        .map_err(|_| "no serial devices found: is the board plugged in and on?".to_string())?
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .find(|p| {
            let n = p.to_string_lossy();
            n.contains("Digilent") && n.contains("if01")
        })
        .map(|p| p.to_string_lossy().into_owned())
        .ok_or_else(|| "Basys 3 UART not found in /dev/serial/by-id".into())
}

fn run() -> Result<(), String> {
    let port = env::var("PORT").or_else(|_| find_port())?;
    let mut key = HwKey::open(&port)?;
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None | Some("demo") => demo(&mut key),
        Some("info") => {
            println!("key loaded: {}", key.has_key()?);
            Ok(())
        }
        Some("rotate") => {
            press("the new key");
            key.rotate()?;
            println!("new key id {}", key_id(&key.public_key()?));
            Ok(())
        }
        Some("pubkey") => {
            let pk = key.public_key()?;
            println!("key id {}, {} bytes", key_id(&pk), pk.to_bytes().len());
            if let Some(file) = args.get(1) {
                std::fs::write(file, pk.to_bytes()).map_err(|e| e.to_string())?;
                println!("written to {file}");
            }
            Ok(())
        }
        Some("sign") => {
            let msg = args[1..].join(" ");
            let pk = key.public_key()?;
            press("signing");
            let sig = key.sign(&pk, msg.as_bytes(), b"")?;
            println!("signed {:?} with key {}: valid = {}", msg, key_id(&pk), verify(&pk, msg.as_bytes(), b"", &sig));
            Ok(())
        }
        Some("wipe") => {
            press("wiping the key");
            key.wipe()?;
            println!("key erased");
            Ok(())
        }
        Some(other) => Err(format!("unknown command {other}; use demo|info|rotate|pubkey|sign|wipe")),
    }
}

fn main() {
    if let Err(e) = run() {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}
