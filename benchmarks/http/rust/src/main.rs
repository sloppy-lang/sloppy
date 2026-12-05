// The benchmark app on Rust's standard library alone, with a thread per connection and blocking sockets. See ../../README.md.
//
// This is NOT what Rust can do at its best. Rust's std has no HTTP and no event loop, and real Rust servers use hyper or axum on tokio, which
// would have to be downloaded. So this measures std::net, threads and a small hand-written parser, and says little about Rust.
//
// Like the C server, it finds the end of the head and a Content-Length, and doesn't validate anything else.
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::{SystemTime, UNIX_EPOCH};

const BUFFER: usize = 8192;
const TEXT: &str = "text/plain; charset=utf-8";
const JSON: &str = "application/json";

// RFC 9110's date, since std has no way to format one.
fn http_date(unix: u64) -> String {
    const DAYS: [&str; 7] = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"];
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let days = (unix / 86400) as i64;
    let seconds = unix % 86400;
    // Howard Hinnant's civil_from_days.
    let z = days + 719468;
    let era = z / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + if month <= 2 { 1 } else { 0 };
    format!(
        "{}, {:02} {} {} {:02}:{:02}:{:02} GMT",
        DAYS[(days % 7) as usize],
        day,
        MONTHS[(month - 1) as usize],
        year,
        seconds / 3600,
        seconds / 60 % 60,
        seconds % 60
    )
}

fn find(data: &[u8], what: &[u8]) -> Option<usize> {
    data.windows(what.len()).position(|w| w == what)
}

fn content_length(head: &[u8]) -> usize {
    for line in head.split(|&b| b == b'\n') {
        if line.len() > 15 && line[..15].eq_ignore_ascii_case(b"content-length:") {
            let digits = line[15..].iter().filter(|b| b.is_ascii_digit());
            return digits.fold(0, |n, b| n * 10 + (*b - b'0') as usize);
        }
    }
    0
}

struct Tally {
    sku: String,
    quantity: i64,
    cents: i64,
}

// POST /work, the same steps in every server here: a checksum of the body, then its lines added up by SKU in a hash table, sorted, and written out.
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

struct Answer {
    out: Vec<u8>,
    date: String,
    date_at: u64,
}

impl Answer {
    fn respond(&mut self, status: &str, content_type: &str, body: &[u8]) {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
        if now != self.date_at {
            self.date = http_date(now);
            self.date_at = now;
        }
        write!(self.out, "HTTP/1.1 {}\r\nDate: {}\r\nContent-Length: {}\r\nContent-Type: {}\r\n\r\n", status, self.date, body.len(), content_type).unwrap();
        self.out.extend_from_slice(body);
    }

    fn route(&mut self, head: &[u8], body: &[u8]) {
        if head.starts_with(b"GET /plaintext ") {
            self.respond("200 OK", TEXT, b"Hello, World!");
        } else if head.starts_with(b"GET /json ") {
            self.respond("200 OK", JSON, b"{\"message\":\"Hello, World!\"}");
        } else if head.starts_with(b"GET /users/") {
            let id = &head[11..];
            let id = &id[..id.iter().position(|&b| b == b' ').unwrap_or(0)];
            // Nothing is escaped or decoded, so anything that would need it is refused.
            if id.is_empty() || id.iter().any(|&b| b == b'"' || b == b'\\' || b == b'%' || b == b'/' || b < 0x20) {
                self.respond("400 Bad Request", TEXT, b"Bad Request\n");
            } else {
                let json = format!("{{\"id\":\"{}\"}}", String::from_utf8_lossy(id));
                self.respond("200 OK", JSON, json.as_bytes());
            }
        } else if head.starts_with(b"POST /echo ") {
            self.respond("200 OK", TEXT, body);
        } else if head.starts_with(b"POST /work ") {
            let answer = work(&String::from_utf8_lossy(body));
            self.respond("200 OK", JSON, answer.as_bytes());
        } else {
            self.respond("404 Not Found", TEXT, b"Not Found\n");
        }
    }
}

fn serve(mut stream: TcpStream) -> std::io::Result<()> {
    stream.set_nodelay(true)?;
    let mut buf = [0u8; BUFFER];
    let mut len = 0;
    let mut answer = Answer { out: Vec::with_capacity(BUFFER), date: String::new(), date_at: 0 };
    loop {
        let got = stream.read(&mut buf[len..])?;
        if got == 0 {
            return Ok(());
        }
        len += got;
        let mut pos = 0;
        answer.out.clear();
        while let Some(end) = find(&buf[pos..len], b"\r\n\r\n") {
            let head = &buf[pos..pos + end + 4];
            let body_len = content_length(head);
            if head.len() + body_len > BUFFER {
                return Ok(());
            }
            if len - pos < head.len() + body_len {
                break;
            }
            answer.route(head, &buf[pos + head.len()..pos + head.len() + body_len]);
            pos += head.len() + body_len;
        }
        stream.write_all(&answer.out)?;
        buf.copy_within(pos..len, 0);
        len -= pos;
        if len == BUFFER {
            return Ok(());
        }
    }
}

fn main() {
    let listener = TcpListener::bind("127.0.0.1:18087").expect("can't listen");
    for stream in listener.incoming().flatten() {
        std::thread::spawn(move || {
            let _ = serve(stream);
        });
    }
}
