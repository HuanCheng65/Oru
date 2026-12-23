//! Command-line driver over the same API the app uses, for end-to-end tests.
//!
//!   arc info <archive> [password]
//!   arc x <archive> <empty-dest> [password]
//!   arc xs <archive> <empty-dest> <strip-prefix> <index,...> [password]
//!   arc t <archive> [password]
//!   arc enc <archive> <encoding-id>
//!   arc u <archive> <request.json> [password-to-open]   (prints UpdateResult;
//!         ARC_CANCEL=1 cancels at the first progress report)
//!   arc c <output> <source>... [--7z | --format <name>] [--pw <password> [--aes]] [--encrypt-names]
//!         [--volume <bytes>] [--level store|fast|normal|small] [--mac] [--exact-names]
//!         [--no-git] [--no-vcs] [--no-secrets] [--exclude <pattern>]... [--cancel-midway]
//!
//! ARC_7Z_LIB must point at lib7zarc.dylib (vendor/7zip/build-lib.sh).
use std::path::Path;

use arccore::archive::Archive;
use arccore::model::{ArchiveFormat, CompressRequest, ExtractRequest, Filter, Level, UpdateRequest, ZipEncryption};

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let lib = std::env::var("ARC_7Z_LIB").expect("set ARC_7Z_LIB");
    arccore::sevenzip::load_library(Path::new(&lib)).expect("load the 7-Zip library");
    let progress = |d: u64, t: u64| {
        eprint!("\r{:>5.1}%", d as f64 * 100.0 / t.max(1) as f64);
        true
    };
    // With ARC_LOW_SPACE set the floor asks: "continue" answers yes. Unset,
    // reaching the floor fails with disk_full.
    let low_space = |free: u64| {
        let go = std::env::var("ARC_LOW_SPACE").is_ok_and(|v| v == "continue");
        eprintln!("\nlow space: {free} bytes free; {}", if go { "continuing" } else { "stopping" });
        go
    };
    let r = match a[1].as_str() {
        "info" => Archive::open(Path::new(&a[2]), a.get(3).map(|s| s.as_str()))
            .map(|ar| serde_json::to_string_pretty(&ar.info()).expect("json")),
        "t" => Archive::open(Path::new(&a[2]), a.get(3).map(|s| s.as_str()))
            .and_then(|ar| ar.test(a.get(3).map(|s| s.as_str()), &|_, _| true))
            .map(|r| serde_json::to_string(&r).expect("json")),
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
                rename_case_collisions: false,
                space_floor: std::env::var("ARC_SPACE_FLOOR").ok().map(|v| v.parse().expect("ARC_SPACE_FLOOR: bytes")),
                ask_low_space: std::env::var("ARC_LOW_SPACE").is_ok(),
                skip_damaged: std::env::var("ARC_SKIP_DAMAGED").is_ok(),
            };
            let t = std::time::Instant::now();
            let r = ar.extract(&req, &progress, &low_space)?;
            Ok(format!("\nextracted in {:.3}s, damaged: {:?} unsure: {}", t.elapsed().as_secs_f64(), r.damaged, r.unsure))
        }),
        // salvage: s <archive> <existing folder>
        "s" => arccore::salvage::salvage(Path::new(&a[2]), &progress).and_then(|s| {
            let mut ar = s.archive;
            let req = serde_json::from_value(serde_json::json!({ "dest": a[3], "rename_case_collisions": false })).expect("request");
            ar.extract(&req, &progress, &low_space)?;
            Ok(format!("\nfound {} lost {:?} stopped {} unsure {}", ar.info().entries.len(), s.lost, s.stopped, s.unsure))
        }),
        // Selective extraction, as 解压所选 and drag-out do it.
        "xs" => Archive::open(Path::new(&a[2]), a.get(6).map(|s| s.as_str())).and_then(|mut ar| {
            let req = ExtractRequest {
                indices: Some(a[5].split(',').map(|i| i.parse().expect("index")).collect()),
                dest: a[3].clone(),
                strip_prefix: a[4].clone(),
                password: a.get(6).cloned(),
                quarantine_from: Some(a[2].clone()),
                rename_case_collisions: false,
                space_floor: std::env::var("ARC_SPACE_FLOOR").ok().map(|v| v.parse().expect("ARC_SPACE_FLOOR: bytes")),
                ask_low_space: std::env::var("ARC_LOW_SPACE").is_ok(),
                skip_damaged: std::env::var("ARC_SKIP_DAMAGED").is_ok(),
            };
            let r = ar.extract(&req, &progress, &low_space)?;
            Ok(format!("extracted, damaged: {:?}", r.damaged))
        }),
        "u" => Archive::open(Path::new(&a[2]), a.get(4).map(|s| s.as_str())).and_then(|mut ar| {
            let json = std::fs::read_to_string(&a[3]).expect("read the request");
            let req: UpdateRequest = serde_json::from_str(&json).expect("parse the request");
            let cancel = std::env::var("ARC_CANCEL").is_ok();
            let r = ar.update(&req, &|d, t| !cancel && progress(d, t))?;
            Ok(serde_json::to_string(&r).expect("json"))
        }),
        "c" => {
            let mut sources = Vec::new();
            let mut pw = None;
            let mut aes = false;
            let mut format = ArchiveFormat::Zip;
            let mut windows_names = true;
            let mut filter = Filter::default();
            let mut encrypt_names = false;
            let mut volume_size = None;
            let mut cancel_midway = false;
            let mut keep_mac_metadata = false;
            let mut level = Level::Normal;
            let mut it = a[3..].iter();
            while let Some(s) = it.next() {
                match s.as_str() {
                    "--pw" => pw = it.next().cloned(),
                    "--aes" => aes = true,
                    "--7z" => format = ArchiveFormat::SevenZ,
                    "--format" => {
                        let name = it.next().expect("--format needs a name");
                        format = serde_json::from_value(name.as_str().into()).expect("format");
                    }
                    "--exact-names" => windows_names = false,
                    "--no-git" => filter.git_ignored = true,
                    "--no-vcs" => filter.version_control = true,
                    "--no-secrets" => filter.sensitive = true,
                    "--exclude" => filter.names.push(it.next().expect("--exclude needs a pattern").clone()),
                    "--encrypt-names" => encrypt_names = true,
                    "--volume" => volume_size = Some(it.next().expect("--volume needs bytes").parse().expect("bytes")),
                    "--cancel-midway" => cancel_midway = true,
                    "--mac" => keep_mac_metadata = true,
                    "--level" => {
                        level = match it.next().expect("--level needs a value").as_str() {
                            "store" => Level::Store,
                            "fast" => Level::Fast,
                            "normal" => Level::Normal,
                            "small" => Level::Small,
                            other => panic!("unknown level {other}"),
                        }
                    }
                    _ => sources.push(s.clone()),
                }
            }
            let req = CompressRequest {
                sources,
                output: a[2].clone(),
                format,
                encryption: if format == ArchiveFormat::Zip {
                    pw.as_ref().map(|_| if aes { ZipEncryption::Aes256 } else { ZipEncryption::Standard })
                } else {
                    None
                },
                windows_names,
                filter,
                password: pw,
                encrypt_names,
                volume_size,
                level,
                keep_mac_metadata,
                comment: None,
            };
            let t = std::time::Instant::now();
            // Answers "stop" once half is done, as the app's cancel does.
            let halfway = |d: u64, total: u64| !(cancel_midway && d * 2 >= total.max(1));
            arccore::compress::compress(&req, &halfway)
                .map(|r| format!("\n{} files, renamed {:?}, outputs {:?}, {:.3}s", r.files, r.renamed, r.outputs, t.elapsed().as_secs_f64()))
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
