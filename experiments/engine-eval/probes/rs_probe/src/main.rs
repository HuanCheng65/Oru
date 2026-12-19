//! Rust-crate probe: zip (zip2) and sevenz-rust2.
//!
//!   rs_probe zip-names  <a.zip>           raw name bytes, flag bit 11, decoded name
//!   rs_probe zip-list   <a.zip>           open + read central directory only
//!   rs_probe zip-null   <a.zip> [threads] decode all entries into a sink
//!   rs_probe zip-one    <a.zip> <index>   decode a single entry
//!   rs_probe zip-x      <a.zip> <dest>    parallel extract to disk (par_extract_from_path)
//!   rs_probe zip-pass   <a.zip> <pass>    decrypt-and-decode all entries
//!   rs_probe 7z-null    <a.7z> [pass]     decode all entries into a sink
//!
//! Every error is fatal: the probe reports what failed and exits 1.
use std::fs::File;
use std::io::{self, Cursor, Read};
use std::time::Instant;

use rayon::prelude::*;
use zip::ZipArchive;

type Res<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

fn load(path: &str) -> Res<&'static [u8]> {
    // The whole archive is mapped into memory once so that worker threads can
    // each hold a cheap Cursor clone; the benchmark measures decode, not I/O.
    Ok(Box::leak(std::fs::read(path)?.into_boxed_slice()))
}

fn sink(r: &mut dyn Read) -> io::Result<u64> {
    io::copy(r, &mut io::sink())
}

fn main() -> Res<()> {
    let a: Vec<String> = std::env::args().collect();
    if a.len() < 3 {
        return Err("usage: rs_probe <mode> <archive> [arg]".into());
    }
    let (mode, path) = (a[1].as_str(), a[2].as_str());
    let t0 = Instant::now();
    let (entries, bytes): (usize, u64) = match mode {
        "zip-names" => {
            let mut z = ZipArchive::new(File::open(path)?)?;
            for i in 0..z.len() {
                let f = z.by_index_raw(i)?;
                let raw = f.name_raw();
                let utf8_flag = std::str::from_utf8(raw).is_ok();
                let decoded = match f.name() {
                    Ok(n) => n.to_string(),
                    Err(e) => format!("(error: {e})"),
                };
                println!("{i}\thex={}\tvalid_utf8={utf8_flag}\tname={decoded}",
                         raw.iter().map(|b| format!("{b:02x}")).collect::<String>());
            }
            (z.len(), 0)
        }
        "zip-list" => {
            let z = ZipArchive::new(File::open(path)?)?;
            (z.len(), 0)
        }
        "zip-null" => {
            let threads: usize = a.get(3).map(|s| s.parse()).transpose()?.unwrap_or(1);
            let data = load(path)?;
            let z = ZipArchive::new(Cursor::new(data))?;
            let n = z.len();
            let pool = rayon::ThreadPoolBuilder::new().num_threads(threads).build()?;
            let total: u64 = pool.install(|| {
                (0..n).into_par_iter()
                    .map_init(|| z.clone(), |z, i| -> Res<u64> {
                        let mut f = z.by_index(i)?;
                        Ok(sink(&mut f)?)
                    })
                    .try_reduce(|| 0, |x, y| Ok(x + y))
            })?;
            (n, total)
        }
        "zip-one" => {
            let idx: usize = a.get(3).ok_or("index required")?.parse()?;
            let mut z = ZipArchive::new(File::open(path)?)?;
            let mut f = z.by_index(idx)?;
            (1, sink(&mut f)?)
        }
        "zip-x" => {
            let dest = a.get(3).ok_or("dest required")?;
            let mut z = ZipArchive::new(File::open(path)?)?;
            let n = z.len();
            z.par_extract_from_path(path, dest)?;
            (n, 0)
        }
        "zip-pass" => {
            let pass = a.get(3).ok_or("password required")?;
            let mut z = ZipArchive::new(File::open(path)?)?;
            let mut total = 0;
            for i in 0..z.len() {
                let mut f = z.by_index_decrypt(i, pass.as_bytes())?;
                total += sink(&mut f)?;
            }
            (z.len(), total)
        }
        "7z-null" => {
            let pass = a.get(3).map(|p| sevenz_rust2::Password::from(p.as_str()))
                .unwrap_or_else(sevenz_rust2::Password::empty);
            let mut r = sevenz_rust2::ArchiveReader::open(path, pass)?;
            let mut n = 0usize;
            let mut total = 0u64;
            r.for_each_entries(|_e, rd| {
                n += 1;
                total += io::copy(rd, &mut io::sink())
                    .map_err(|e| sevenz_rust2::Error::Io(e, "sink".into()))?;
                Ok(true)
            })?;
            (n, total)
        }
        _ => return Err(format!("unknown mode {mode}").into()),
    };
    if mode != "zip-names" {
        println!("entries={entries} bytes={bytes} seconds={:.3}", t0.elapsed().as_secs_f64());
    }
    Ok(())
}
