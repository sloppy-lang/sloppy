// Each step of `POST /work` on its own, as parts.slop has them. Built with rustc -C opt-level=3, as cargo --release does.
use std::collections::HashMap;
use std::hint::black_box;
use std::time::Instant;

#[derive(Clone)]
struct Tally {
    sku: String,
    quantity: i64,
    cents: i64,
}

#[inline(never)]
fn digest(body: &str) -> i64 {
    let mut digest: u32 = 2166136261;
    for _ in 0..4 {
        for &byte in body.as_bytes() {
            digest = (digest ^ byte as u32).wrapping_mul(16777619);
        }
    }
    digest as i64
}

#[inline(never)]
fn split_all(body: &str) -> i64 {
    let mut count = 0;
    for line in body.split('\n') {
        if line.is_empty() {
            continue;
        }
        let fields: Vec<&str> = line.split(',').collect();
        count += fields.len() as i64;
    }
    count
}

#[inline(never)]
fn parse_all(fields: &[&str]) -> i64 {
    let mut total = 0;
    for field in fields {
        total += field.parse::<i64>().unwrap_or(0);
    }
    total
}

#[inline(never)]
fn tally_all(skus: &[&str]) -> i64 {
    let mut tallies: HashMap<String, Tally> = HashMap::new();
    for sku in skus {
        let tally = tallies.entry(sku.to_string()).or_insert_with(|| Tally { sku: sku.to_string(), quantity: 0, cents: 0 });
        tally.quantity += 1;
        tally.cents += 3;
    }
    tallies.len() as i64
}

#[inline(never)]
fn sort_all(tallies: &[Tally]) -> i64 {
    let mut sorted: Vec<&Tally> = tallies.iter().collect();
    sorted.sort_by(|a, b| b.cents.cmp(&a.cents).then_with(|| a.sku.cmp(&b.sku)));
    black_box(sorted.as_ptr());
    sorted.len() as i64
}

#[inline(never)]
fn show_all(tallies: &[Tally]) -> i64 {
    let items: Vec<String> = tallies.iter().map(|t| format!("{{\"sku\":\"{}\",\"quantity\":{},\"cents\":{}}}", t.sku, t.quantity, t.cents)).collect();
    format!("{{\"lines\":{},\"total\":{},\"digest\":{},\"items\":[{}]}}", 32, 1234567, 2166136261u32, items.join(",")).len() as i64
}

fn report(name: &str, count: u64, mut f: impl FnMut() -> i64) {
    let from = Instant::now();
    let mut sum = 0;
    for _ in 0..count {
        sum += black_box(f());
    }
    println!("{}: {} ns ({})", name, from.elapsed().as_nanos() as u64 / count, sum / count as i64);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let body = std::fs::read_to_string(&args[1]).unwrap();
    let count: u64 = args[2].parse().unwrap();
    let mut skus = Vec::new();
    let mut numbers = Vec::new();
    let mut tallies: HashMap<String, Tally> = HashMap::new();
    for line in body.split('\n') {
        if line.is_empty() {
            continue;
        }
        let fields: Vec<&str> = line.split(',').collect();
        skus.push(fields[0]);
        numbers.push(fields[1]);
        numbers.push(fields[2]);
        let quantity: i64 = fields[1].parse().unwrap_or(0);
        let cents: i64 = fields[2].parse().unwrap_or(0);
        let tally = tallies.entry(fields[0].to_string()).or_insert_with(|| Tally { sku: fields[0].to_string(), quantity: 0, cents: 0 });
        tally.quantity += quantity;
        tally.cents += quantity * cents;
    }
    let list: Vec<Tally> = tallies.values().cloned().collect();
    report("valid ", count, || String::from_utf8_lossy(black_box(body.as_bytes())).len() as i64);
    report("digest", count, || digest(black_box(&body)));
    report("split ", count, || split_all(black_box(&body)));
    report("parse ", count, || parse_all(black_box(&numbers)));
    report("tally ", count, || tally_all(black_box(&skus)));
    report("sort  ", count, || sort_all(black_box(&list)));
    report("show  ", count, || show_all(black_box(&list)));
}
