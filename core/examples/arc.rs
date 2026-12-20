//! Command-line driver over the same API the app uses, for end-to-end tests.
//!
//!   arc info <archive> [password]
//!   arc x <archive> <empty-dest> [password]
//!   arc xs <archive> <empty-dest> <strip-prefix> <index,...> [password]
//!   arc enc <archive> <encoding-id>
//!   arc c <output.zip> <source>... [--pw <password> [--aes]]
//!
//! ARC_7Z_LIB must point at lib7zarc.dylib (vendor/7zip/build-lib.sh).
use std::path::Path;

use arccore::archive::Archive;
use arccore::model::{CompressRequest, ExtractRequest, Level, ZipEncryption};

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let lib = std::env::var("ARC_7Z_LIB").expect("set ARC_7Z_LIB");
    arccore::sevenzip::load_library(Path::new(&lib)).expect("load the 7-Zip library");
    let progress = |d: u64, t: u64| {
        eprint!("\r{:>5.1}%", d as f64 * 100.0 / t.max(1) as f64);
        true
    };
    let r = match a[1].as_str() {
        "info" => Archive::open(Path::new(&a[2]), a.get(3).map(|s| s.as_str()))
            .map(|ar| serde_json::to_string_pretty(&ar.info()).expect("json")),
        "enc" => Archive::open(Path::new(&a[2]), None).and_then(|mut ar| {
            ar.set_encoding(&a[3])?;
            Ok(ar.info().entries.iter().map(|e| e.path.clone()).collect::<Vec<_>>().join("\n"))
        }),
        "x" => Archive::open(Path::new(&a[2]), a.get(4).map(|s| s.as_str())).and_then(|mut ar| {
            let req = ExtractRequest {
                indices: None,
                dest: a[3].clone(),
                strip_prefix: String::new(),
                password: a.get(4).cloned(),
                quarantine_from: Some(a[2].clone()),
            };
            let t = std::time::Instant::now();
            ar.extract(&req, &progress)?;
            Ok(format!("\nextracted in {:.3}s", t.elapsed().as_secs_f64()))
        }),
        // Selective extraction, as 解压所选 and drag-out do it.
        "xs" => Archive::open(Path::new(&a[2]), a.get(6).map(|s| s.as_str())).and_then(|mut ar| {
            let req = ExtractRequest {
                indices: Some(a[5].split(',').map(|i| i.parse().expect("index")).collect()),
                dest: a[3].clone(),
                strip_prefix: a[4].clone(),
                password: a.get(6).cloned(),
                quarantine_from: Some(a[2].clone()),
            };
            ar.extract(&req, &progress)?;
            Ok("extracted".to_owned())
        }),
        "c" => {
            let mut sources = Vec::new();
            let mut pw = None;
            let mut aes = false;
            let mut it = a[3..].iter();
            while let Some(s) = it.next() {
                match s.as_str() {
                    "--pw" => pw = it.next().cloned(),
                    "--aes" => aes = true,
                    _ => sources.push(s.clone()),
                }
            }
            let req = CompressRequest {
                sources,
                output: a[2].clone(),
                encryption: pw.as_ref().map(|_| if aes { ZipEncryption::Aes256 } else { ZipEncryption::Standard }),
                password: pw,
                level: Level::Normal,
            };
            let t = std::time::Instant::now();
            arccore::compress::compress(&req, &progress)
                .map(|r| format!("\n{} files, renamed {:?}, {:.3}s", r.files, r.renamed, t.elapsed().as_secs_f64()))
        }
        other => panic!("unknown command {other}"),
    };
    match r {
        Ok(s) => println!("{s}"),
        Err(e) => {
            println!("ERROR {}", serde_json::to_string(&e).expect("json"));
            std::process::exit(1);
        }
    }
}
