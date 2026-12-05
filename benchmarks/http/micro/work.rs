// The handler behind `POST /work` in the Rust server, on its own, with no sockets. See ../README.md. Built with rustc -C opt-level=3, as cargo --release does.
use std::collections::HashMap;
use std::time::Instant;

struct Tally {
    sku: String,
    quantity: i64,
    cents: i64,
}

// The same as ../rust/src/main.rs.
#[inline(never)]
fn work(body: &str) -> String {
    let mut digest: u32 = 2166136261;
    for _ in 0..4 {
        for &byte in body.as_bytes() {
            digest = (digest ^ byte as u32).wrapping_mul(16777619);
        }
    }
    let mut tallies: HashMap<String, Tally> = HashMap::new();
    let mut lines = 0;
    let mut total = 0;
    for line in body.split('\n') {
        if line.is_empty() {
            continue;
        }
        let fields: Vec<&str> = line.split(',').collect();
        let quantity: i64 = fields[1].parse().unwrap_or(0);
        let cents: i64 = fields[2].parse().unwrap_or(0);
        let tally = tallies.entry(fields[0].to_string()).or_insert_with(|| Tally { sku: fields[0].to_string(), quantity: 0, cents: 0 });
        tally.quantity += quantity;
        tally.cents += quantity * cents;
        lines += 1;
        total += quantity * cents;
    }
    let mut sorted: Vec<&Tally> = tallies.values().collect();
    sorted.sort_by(|a, b| b.cents.cmp(&a.cents).then_with(|| a.sku.cmp(&b.sku)));
    let items: Vec<String> = sorted.iter().map(|t| format!("{{\"sku\":\"{}\",\"quantity\":{},\"cents\":{}}}", t.sku, t.quantity, t.cents)).collect();
    format!("{{\"lines\":{},\"total\":{},\"digest\":{},\"items\":[{}]}}", lines, total, digest, items.join(","))
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let bytes = std::fs::read(&args[1]).unwrap();
    let count: u64 = args[2].parse().unwrap();
    let from = Instant::now();
    let mut length = 0;
    for _ in 0..count {
        // The server does this too, to get a &str from the body.
        length += work(&String::from_utf8_lossy(&bytes)).len();
    }
    println!("work: {} ns, answers {} bytes", from.elapsed().as_nanos() as u64 / count, length as u64 / count);
}
