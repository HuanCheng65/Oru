# 7-Zip as a library: spike

Question: can we drop the 7zz command line for 7z/RAR/split archives and
call 7-Zip's format library (`7z.so`) in-process instead, to get the
four things the CLI cannot give us?

1. progress at byte granularity, not whole percent;
2. the password handed over through a callback, not on the command line
   where other processes of the same user can read it;
3. cancel from inside the progress callback;
4. RAR and RAR5 decoding in a library we build ourselves.

Answer: yes, all four. Details and the traps that decide the shim's
design are below.

## How to reproduce

```
./build.sh <work-dir>          # fetches 7z2606-src.tar.xz (sha-pinned), builds 7z.so and the spike
./run.sh <7zcl> <corpus>/fmt <scratch-dir>
```

The corpus is the one `experiments/engine-eval/gen_corpus.py` builds.
`Client7z.patch` is the change to 7-Zip's own sample client
(`CPP/7zip/UI/Client7z`): logging in every callback, format chosen by id,
a volume callback, and a two-stage open for `.001` splits.

Build notes:
- `Bundles/Format7zF/makefile.gcc` with `cmpl_mac_arm64.mak` is the
  target that builds `7z.so`: all formats, RAR1–5 decoders, RAR and 7z
  AES, 2.2 MB.
- Link with Xcode's SDK (`xcrun --sdk macosx clang++`); the
  CommandLineTools SDK's `libc++.tbd` fails for arm64 macOS.

## Results

| Need | Result |
|---|---|
| Byte progress | `SetCompleted` is called about every 170 KB: ~2,300 times for a 400 MB 7z. |
| Password by callback | Open asks for header-encrypted archives; Extract asks for data-encrypted ones. |
| Cancel | `E_ABORT` from `SetCompleted` stops Extract and returns `E_ABORT`. |
| RAR / RAR5 | All 15 RAR fixtures that were run extract, including solid, filters, Unicode, BLAKE2, ARM filter, Win32 attributes, encrypted, and encrypted names. The symlink and hard-link fixtures were not run. |
| Multi-volume | RAR4 `.partN`, RAR5 `.partNN` and spanned `.z01` open through `IArchiveOpenVolumeCallback`. A `.001` split opens with the Split handler, then the inner archive opens on its item stream, which is seekable. |

Only the four multi-volume sets were hash-compared against 7zz; the
other fixtures were checked by file count alone. Three of the four
match. The RAR4 set differs only because the library hands a symlink
over as data. `kpidSymLink` / POSIX mode carries the
information, so the shim must create links itself, and our `Sink`
already does that with its escape checks.

## Errors don't come back in the HRESULT

This is the part that decides the shim's API. Extract returns `S_OK` in
most failure cases:

| Situation | What the library does | Our error |
|---|---|---|
| Header-encrypted, no password | password callback asked, we return `E_ABORT`, Open returns `E_ABORT` | NeedPassword |
| Header-encrypted, wrong password | Open returns `S_FALSE` after the callback; RAR4 also sets `0x4` (`kpv_ErrorFlags_EncryptedHeadersError`) | WrongPassword |
| Data-encrypted 7z, wrong password | Extract `S_OK`; each item `kDataError` (2) | Planned, not tested: WrongPassword when the item is encrypted (`kpidEncrypted`), otherwise Other with the operation result as detail |
| Data-encrypted RAR5, wrong password | Extract `S_OK`; item `kWrongPassword` (9) | WrongPassword |
| Truncated 7z | Open `S_FALSE`; `kpidErrorFlags` = `0x20` (UnexpectedEnd), readable after the failed Open | Truncated |
| Truncated RAR5 | Open and Extract `S_OK`, every reported item OK, but only 2 of 7 items exist; archive `kpidErrorFlags` = `0x20` | Truncated |
| Not this format | Open `S_FALSE`, error flag `0x1` (IsNotArc) | try the next format, then Unsupported |

So the shim must:
- record whether the password callback ran and whether it had a password
  to give;
- collect every `SetOperationResult`;
- read `kpidErrorFlags` after Open, even when Open failed, and again after
  Extract.

The CLI does the same: see `CArc::ReadBasicProps` in
`UI/Common/OpenArchive.cpp`.

## Format detection

The CLI's detection lives in its front end, not in the library. The
library exposes 60 formats through `GetNumberOfFormats` and
`GetHandlerProperty2`, each with name, extensions, signature (or
multi-signature) and signature offset, in a fixed order. Rar (`03`) and
Rar5 (`CC`) share `.rar` but differ in signature.

## Migration result

`parity-cli.jsonl` is the 7zz backend, `parity-lib.jsonl` the library
backend, both from `parity.py`; `parity_diff.py` compares them. 42 of 46
cases match. The four that differ are deliberate:

- `missing/split7z`: a `.001` set without its second part was Truncated
  and is now MissingVolume, naming the part.
- `stream/xz`, `stream/bz2`, `stream/zst`: the 7zz listing had no entry
  for a bare compressed stream (the app showed an empty archive while
  extraction produced a file). The entry is now listed, named after the
  archive; `.bz2` and `.zst` do not record the size, so it is `None`.

`parity.py` extracts everything. `selective.py` covers what the app
extracts piecemeal (解压所选, subfolders, drag-out, Quick Look): single
entries from solid 7z and RAR blocks, a subfolder with its prefix
stripped, a split, and a hard link or symlink alone. Two things the full
run could not show came out of it: solid blocks report the entries they
decode but were not asked for (ask mode skip), and a hard link alone
needs its target's data, which is then written under the link's name.
