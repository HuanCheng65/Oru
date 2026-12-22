//! Filename encoding: detection over all names of an archive, and decoding.
//!
//! Names stored as valid UTF-8 are always read as UTF-8. The legacy encoding
//! chosen (detected or picked by the user) applies to every other name.
//! Detection runs over all legacy names together because a single short name
//! carries too little signal.
use encoding_rs::Encoding;
use unicode_normalization::UnicodeNormalization;

use crate::error::{ArcError, Result};
use crate::model::{EncodingChoice, EncodingInfo};

/// Encodings offered, in menu order. `id` is what the app sends back.
pub const CHOICES: &[(&str, &str)] = &[
    ("gbk", "简体中文（GBK）"),
    ("big5", "繁体中文（Big5）"),
    ("shift_jis", "日文（Shift_JIS）"),
    ("euc-kr", "韩文（EUC-KR）"),
    ("cp437", "西文（DOS）"),
    ("windows-1252", "西文（Windows）"),
    ("cp866", "西里尔文（DOS）"),
    ("windows-1251", "西里尔文（Windows）"),
    ("utf-8", "Unicode（UTF-8）"),
];

/// Initial reading when the detector is unsure, in order of likelihood for
/// this app's users.
const PREFERRED: &[&str] = &["gbk", "big5", "shift_jis", "euc-kr"];

/// Below this many non-ASCII bytes the detector's guess is not trusted.
/// Chosen from the corpus: a single two-character GBK name (4 bytes) is
/// misread by every detector tried, three or more names are read correctly.
const MIN_CONFIDENT_BYTES: usize = 16;

fn encoding_for(id: &str) -> Option<&'static Encoding> {
    match id {
        "gbk" => Some(encoding_rs::GBK),
        "big5" => Some(encoding_rs::BIG5),
        "shift_jis" => Some(encoding_rs::SHIFT_JIS),
        "euc-kr" => Some(encoding_rs::EUC_KR),
        "windows-1252" => Some(encoding_rs::WINDOWS_1252),
        "cp866" => Some(encoding_rs::IBM866),
        "windows-1251" => Some(encoding_rs::WINDOWS_1251),
        "utf-8" => Some(encoding_rs::UTF_8),
        _ => None, // cp437 has no encoding_rs codec; handled below.
    }
}

const CP437_HIGH: &str = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»\
░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀\
αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";

fn decode_cp437(raw: &[u8]) -> String {
    let high: Vec<char> = CP437_HIGH.chars().collect();
    debug_assert_eq!(high.len(), 128);
    raw.iter()
        .map(|&b| if b < 0x80 { b as char } else { high[(b - 0x80) as usize] })
        .collect()
}

/// `raw` as text: UTF-8 if it is valid UTF-8, else in encoding `id`.
pub fn decode_text(raw: &[u8], id: &str) -> String {
    if let Ok(s) = std::str::from_utf8(raw) {
        s.to_owned()
    } else if id == "cp437" {
        decode_cp437(raw)
    } else {
        let enc = encoding_for(id).unwrap_or_else(|| panic!("unknown encoding id {id}"));
        enc.decode_without_bom_handling(raw).0.into_owned()
    }
}

/// Decode one stored name with the archive's legacy encoding `id`.
/// Returns the name normalized for use as a path: NFC, `/` separators.
pub fn decode_name(raw: &[u8], id: &str) -> String {
    let text = decode_text(raw, id);
    // Separators are fixed after decoding: in Shift_JIS and Big5 the byte 0x5C
    // can be the second half of a character, so it must not be split on.
    text.replace('\\', "/").nfc().collect()
}

fn decodes_cleanly(raw: &[u8], id: &str) -> bool {
    if id == "cp437" {
        return true;
    }
    let enc = encoding_for(id).expect("known id");
    !enc.decode_without_bom_handling(raw).1
}

fn id_for(enc: &'static Encoding) -> Option<&'static str> {
    Some(match enc.name() {
        "GBK" | "gb18030" => "gbk",
        "Big5" => "big5",
        "Shift_JIS" | "EUC-JP" => "shift_jis",
        "EUC-KR" => "euc-kr",
        "windows-1252" => "windows-1252",
        "IBM866" => "cp866",
        "windows-1251" => "windows-1251",
        _ => return None,
    })
}

/// Reads the names in `id` from now on.
pub fn choose(encoding: &mut Option<EncodingInfo>, id: &str) -> Result<()> {
    if !is_known(id) {
        return Err(ArcError::Other(format!("unknown encoding {id}")));
    }
    let enc = encoding.as_mut().ok_or_else(|| ArcError::Other("archive has no legacy file names".into()))?;
    enc.current = id.to_owned();
    // An explicit choice settles the question.
    enc.unsure = false;
    Ok(())
}

/// Detect the legacy encoding of `names` (raw stored bytes).
/// Returns `None` when every name is ASCII or valid UTF-8: nothing to choose.
pub fn detect(names: &[&[u8]]) -> Option<EncodingInfo> {
    let legacy: Vec<&[u8]> = names
        .iter()
        .copied()
        .filter(|n| std::str::from_utf8(n).is_err())
        .collect();
    if legacy.is_empty() {
        return None;
    }
    let mut det = chardetng::EncodingDetector::new(chardetng::Iso2022JpDetection::Deny);
    let mut non_ascii = 0usize;
    for n in &legacy {
        non_ascii += n.iter().filter(|b| **b >= 0x80).count();
        det.feed(n, false);
        det.feed(b"\n", false);
    }
    det.feed(b"", true);
    let guess = det.guess(None, chardetng::Utf8Detection::Deny);
    // A Western single-byte guess for a ZIP is as likely CP437 (DOS tools)
    // as windows-1252; the detector cannot tell them apart.
    let (current, ambiguous) = match id_for(guess) {
        Some("windows-1252") => ("cp437", true),
        Some(id) => (id, false),
        None => ("gbk", true),
    };
    let clean = legacy.iter().all(|n| decodes_cleanly(n, current));
    let unsure = ambiguous || !clean || non_ascii < MIN_CONFIDENT_BYTES;
    // When unsure, start from the reading most likely for this app's (Chinese)
    // users: the first CJK encoding that decodes every name cleanly. The
    // banner still asks the user to confirm.
    let current = if unsure && !ambiguous {
        PREFERRED
            .iter()
            .copied()
            .find(|id| legacy.iter().all(|n| decodes_cleanly(n, id)))
            .unwrap_or(current)
    } else {
        current
    };
    Some(EncodingInfo { current: current.to_owned(), unsure, choices: choices(names) })
}

/// Menu entries, each showing how a representative name reads.
pub fn choices(names: &[&[u8]]) -> Vec<EncodingChoice> {
    // The legacy name with the most non-ASCII bytes shows differences best.
    let sample = names
        .iter()
        .filter(|n| std::str::from_utf8(n).is_err())
        .max_by_key(|n| n.iter().filter(|b| **b >= 0x80).count())
        .copied()
        .unwrap_or(b"");
    let base = |s: String| s.trim_end_matches('/').rsplit('/').next().unwrap_or("").to_owned();
    CHOICES
        .iter()
        .map(|(id, label)| EncodingChoice {
            id: (*id).to_owned(),
            label: (*label).to_owned(),
            sample: base(if *id == "utf-8" {
                String::from_utf8_lossy(sample).into_owned()
            } else {
                decode_name(sample, id)
            }),
        })
        .collect()
}

pub fn is_known(id: &str) -> bool {
    CHOICES.iter().any(|(c, _)| *c == id)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn enc(names: &[&str], codec: &'static Encoding) -> Vec<Vec<u8>> {
        names.iter().map(|n| codec.encode(n).0.into_owned()).collect()
    }

    fn run(names: &[&str], codec: &'static Encoding) -> EncodingInfo {
        let raw = enc(names, codec);
        let refs: Vec<&[u8]> = raw.iter().map(|v| v.as_slice()).collect();
        detect(&refs).expect("legacy names")
    }

    #[test]
    fn gbk_set_is_confident() {
        let i = run(&["新建文件夹/", "新建文件夹/报告_最终版.docx", "照片/2024年春节合影.jpg", "说明.txt"],
                    encoding_rs::GBK);
        assert_eq!((i.current.as_str(), i.unsure), ("gbk", false));
    }

    #[test]
    fn big5_set_is_confident() {
        let i = run(&["資料夾/", "資料夾/簡報_定稿.pptx", "說明文件.txt"], encoding_rs::BIG5);
        assert_eq!((i.current.as_str(), i.unsure), ("big5", false));
    }

    #[test]
    fn sjis_set_is_confident() {
        let i = run(&["フォルダ/", "フォルダ/資料_最終版.xlsx", "説明書.txt"], encoding_rs::SHIFT_JIS);
        assert_eq!((i.current.as_str(), i.unsure), ("shift_jis", false));
    }

    #[test]
    fn short_name_is_unsure_but_starts_from_gbk() {
        let i = run(&["报告.txt"], encoding_rs::GBK);
        assert!(i.unsure);
        assert_eq!(i.current, "gbk");
    }

    #[test]
    fn utf8_needs_no_choice() {
        assert!(detect(&[b"plain.txt", "中文.txt".as_bytes()]).is_none());
    }

    #[test]
    fn sjis_backslash_byte_is_not_a_separator() {
        // "表" in Shift_JIS is 0x95 0x5C.
        let raw = encoding_rs::SHIFT_JIS.encode("表.txt").0.into_owned();
        assert_eq!(raw[1], b'\\');
        assert_eq!(decode_name(&raw, "shift_jis"), "表.txt");
    }

    #[test]
    fn cp437_table_is_complete() {
        assert_eq!(CP437_HIGH.chars().count(), 128);
        assert_eq!(decode_cp437(&[0x43, 0x61, 0x66, 0x82]), "Café");
    }
}
