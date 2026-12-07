---
name: download-aria2-cli
description: Use when downloading large or unreliable files with aria2c on Windows — big files, ISOs, model weights, datasets, archives, installers, magnets or torrents — or when a download must resume after interruption, be verified against a SHA-256, be rate-limited, be queued in the background, or when curl/Invoke-WebRequest truncated or failed. Covers the parameter template that actually accelerates, the exit codes that mean something, and the flags that silently do nothing if omitted.
---

# aria2 CLI (aria2c)

aria2 is a multi-protocol downloader with real CLI binaries on every platform.
`aria2c` version 1.37.0 is the reference build; on Windows the official release
is `aria2-1.37.0-win-64bit-build1.zip` (its `aria2c.exe` hashes to
`BE2099C2…D70C2`). Any recent 1.36+ behaves the same for the flags below.

Two ways to drive it, and they are **not interchangeable**:

| | `scripts/aria2cli.py` | raw `aria2c` |
|---|---|---|
| For | anything scripted or agent-driven | one-off manual experiments |
| Speed cap | `--limit 2M` | `--max-download-limit=2M` |
| Checksum | `--sha256 <hex>` | `--checksum=sha-256=<hex> --check-integrity=true` |
| Rename control | `--no-rename`, `--force` | `--auto-file-renaming=false`, `--continue=false` |
| Exit 32 cleanup | deletes the file | **keeps** the file |
| Connections | clamped to 1–16 silently | fails with exit 28 |

**`--sha256`, `--no-rename`, `--force` and `--limit` do not exist in raw
aria2c.** Raw rejects all four with exit 28. If you fall back to section 5,
you lose checksumming and throttling — re-add them with the raw names above.

## ⚠ CRITICAL RULES (read first)

1. **`-k` is not optional.** aria2's default `--min-split-size` is **20M**, so
   it will not split a range smaller than 40 MB. `-x10 -s10` alone gives
   **1 connection**; add `-k 1M` and you get 10. Measured on a 15.8 MB file.
   Every "aria2 is slow" report is usually a missing `-k`.
2. **`-x` cannot exceed 16.** aria2 hard-rejects it:
   `max-connection-per-server must be between 1 and 16` → **exit 28**. `-s`
   has no upper *bound*, but it has a lower one: `-s 0` → **exit 28**.
   `-s16 -x16` is the real ceiling. The wrapper clamps `-x` (`0` → 1,
   `32` → 16) but does not touch a bad `-s`; give it a sane value.
3. **Never let options land in a passthrough bucket.** A wrapper built on
   `argparse.REMAINDER` forwards every option after the URL verbatim; because
   aria2c accepts **long-option prefixes**, `--proxy` silently becomes
   `--proxy-method` → **exit 28**. Put options before the URL, or use this
   wrapper (it parses with `parse_known_args`).
4. **A checksum failure leaves the file on disk — on the raw path.**
   `aria2c --checksum` exits **32** and keeps every byte. **The wrapper deletes
   it** (verified: 15.8 MB removed, exit 32, `checksum mismatch; file removed`).
   `--keep-on-failure` opts out. A 40-byte `.aria2` stub may survive and does
   not poison a later run.
5. **Duplicate-name handling depends on `--continue`.**
   - raw `aria2c` **without** `--continue`: re-running produces
     `file.tar.gz` + `file.tar.1.gz`, exit 0.
   - anything **with** `--continue=true` (the wrapper always sets it): a
     complete existing file is reported as already-finished, **exit 0, one
     file, no rename** (~1.3 s vs ~5 s fresh, so it is not silently
     re-downloading). A partial file is resumed.
   - a real "already exists" failure needs `--continue=false` **and**
     `--auto-file-renaming=false` → **exit 13**. Wrapper `--no-rename` sets
     both; `--no-rename --force` puts `--continue=true` back.
6. **`errorMessage` is often empty.** Branch on `errorCode`, never on the message.

## When to Use This Skill

- download a large file (ISO, model weights, dataset, archive, installer)
- download over a slow or flaky connection, or resume an interrupted one
- verify a download against a published SHA-256
- cap the bandwidth so the user's link is not saturated
- queue several downloads, or hand them to a background daemon
- magnet / `.torrent` / Metalink
- `curl` / `Invoke-WebRequest` returned truncated output or failed

## Step 0 — Verify

```powershell
aria2c --version        # expect: aria2 version 1.37.0
python scripts/aria2cli.py --help
```

Resolution order: an explicit `--aria2c` or `ARIA2C_BIN` (if given, it must
exist — a bad path is **exit 69**, never a silent fallback), then PATH, then
`%USERPROFILE%\Instructions\bin\aria2c.exe`, `%LOCALAPPDATA%\aria2\aria2c.exe`,
`C:\Program Files\aria2\aria2c.exe`.

## The parameter template

These are the flags the wrapper always applies. Memorise the shape; the
numbers are what matter.

```
-x 16 -s 16 -k 1M --file-allocation=none --continue=true --max-tries=5 --retry-wait=2
```

| Flag | Why this value |
|---|---|
| `-x 16` | Hard ceiling is 16; anything higher is exit 28 |
| `-s 16` | Match it to `-x`; `-s` alone above 16 gains nothing |
| `-k 1M` | Without it, files under 40 MB never split |
| `--file-allocation=none` | `prealloc` (the default) reserves the full size up front, so a 20 GB download instantly claims 20 GB even if it never finishes |
| `--continue=true` | Resumes from the `.aria2` control file |
| `--max-tries=5 --retry-wait=2` | Retries 503s instead of giving up |

## Getting a SHA-256 to verify against

`--sha256` needs a digest from a source **other than the file you just
downloaded**. Hashing the downloaded file and comparing it to itself proves
nothing. The wrapper rejects empty, malformed and placeholder (`000…`, `fff…`)
digests with **exit 64 before aria2 starts**, so a typo costs nothing.

Fetch one, then download and verify in one shot. **Select the artifact by
filename** — `urls[0]` is not the file you want (a PyPI release lists ~36
files, and index 0 is usually a platform wheel):

```powershell
$meta = Invoke-RestMethod "https://pypi.org/pypi/numpy/1.26.4/json"
$hex  = ($meta.urls | Where-Object { $_.filename -eq 'numpy-1.26.4.tar.gz' }).digests.sha256
python scripts/aria2cli.py dl "<url>" -d "<dir>" -o "<name>" --sha256 $hex --jsonl
```

Verified: that expression yields `2a02aba9…4912010`, the real digest.
`urls[0].digests.sha256` would yield `9ff0f4f2…13830d0` (a cp310 macOS wheel)
and make the download fail with exit 32 **after deleting a perfectly good
file**. Check the filename, always.

Other sources: a `SHA256SUMS` / `.sha256` asset beside the GitHub release;
the file listing on Hugging Face. **Otherwise ask the user — never invent one.**

### An exit 0 on a rerun does NOT mean the file is intact

Measured on a deliberately corrupted file (same size, two flipped bytes):

| Command | Exit | File afterwards |
|---|---|---|
| plain `dl` rerun | **0** (in 1.2 s) | **still corrupt** — silently accepted |
| `dl --sha256 <correct>` | 0 (in 4.3 s) | **repaired**, hash matches |

So: a bare rerun only means "the filename exists". It neither detects nor
repairs damage. Passing `--sha256` makes aria2 run `--check-integrity`, which
re-downloads the bad chunks. `verify` is therefore only needed when you want
to check a file without the URL, or check many files at once.

### When no digest is published

Then `--sha256` cannot help, and neither can `verify`. Do these instead, in
order, and say plainly that the download is *unverified*:

1. `check "<url>"` first — proves the resource exists before you spend time.
2. Compare the **`completed` event's `bytes`** with the last `progress`
   event's `total`. Do **not** wait for `progress.bytes` to equal
   `total` — measured across 7 runs, the final progress tick always lags by
   0.4–2.8 % and never reaches it. `completed` is the authoritative one.
3. No leftover `.aria2` file also indicates a clean finish (a killed download
   leaves one).
4. If the payload is an archive, list it (`tar -tf`, `unzip -l`) — a truncated
   archive almost always fails to open (`tar -tf` on a half file exits 1 with
   `Truncated input file`).
5. Report **"downloaded, size matches, no checksum available"**, never
   **"verified"**.

## Instructions

### 1. One-shot download (the default choice)

```powershell
python scripts/aria2cli.py dl "<url>" -d "<dir>" -o "<name>" --jsonl
```

Emits JSONL: `started` → `progress` (many) → `completed`, or `error`.
`--quiet-progress` keeps only the first and last events.

Preflight without downloading anything:

```powershell
python scripts/aria2cli.py check "<url>" --jsonl
# {"event":"check","ok":true,"code":0,"meaning":"ok"}                      → exit 0
# {"event":"check","ok":false,"code":3,"meaning":"resource_not_found"}     → exit 3
```

Verify an existing file:

```powershell
python scripts/aria2cli.py verify "<file>" --sha256 <hex> --jsonl
python scripts/aria2cli.py verify "<file>" --sha256 <hex> --delete-on-failure
```

### 2. Background queue

```powershell
python scripts/aria2cli.py daemon start -d "<dir>"        # returns in ~1s
python scripts/aria2cli.py daemon status                   # exit 70 if not running
python scripts/aria2cli.py add "<url>" -o "<name>" --jsonl # → gid
python scripts/aria2cli.py ls --jsonl
python scripts/aria2cli.py wait <gid> --jsonl --timeout 3600
python scripts/aria2cli.py daemon stop
```

The daemon outlives the session and **resumes after a crash**: session state is
written every second (`--save-session-interval=1`), so a task killed mid-flight
returns with the same GID and continues from the same byte. Verified: killed at
16 KB, restarted, resumed at 49 KB under the same GID. (`--input-file` must
point at an existing file or aria2 exits 1 — the wrapper creates it.)

State lives in `%USERPROFILE%\.aria2cli\` (`daemon.json`, `session.txt`).
`ARIA2CLI_HOME` relocates it.

### 3. Batch

```powershell
python scripts/aria2cli.py batch urls.txt -d "<dir>" --jsonl
```

One URL per line, `#` starts a comment. Submitted in a **single**
`system.multicall` request — N tasks, one HTTP round trip. Verified with 3 URLs.

### 4. Rate limiting

```powershell
python scripts/aria2cli.py dl "<url>" -d "<dir>" -o "<name>" --limit 2M
```

aria2 is the only engine tested here that can do this at all (Gopeed has no
throttle field anywhere in its config or API). Use it above a few hundred MB.

**Measured** on a 15.79 MB file, uncapped baseline 3.3–6.3 s (~3 MB/s, 16 conn):

| `--limit` | wall time | throughput | % of cap | connections |
|---|---|---|---|---|
| `2M` | 10.3 s | 1.46 MB/s | 73 % | 16 |
| `1M` | 18.3 s | 841 KB/s | 82 % | 16 |
| `500K` | 36.6 s | 419 KB/s | 82 % | 15–16 |
| `200K` | 86.4 s | 179 KB/s | 89 % | 16 |
| `100K` | 170.8 s | 90 KB/s | 90 % | 16 |

So: **the cap holds to within roughly 10–27 %, and parallelism is never lost** —
the 16 connections stay up even at 100K. Two things follow:

- **Never trust `size ÷ cap` alone.** The achieved rate is below the cap, and
  the shortfall grows as the cap grows (27 % at 2M, 18 % at 1M, 10 % at 100K).
  Planning a deadline from the nominal cap is optimistic; measure or add ~25 %.
- **The per-download overhead is not constant.** Subtracting `size ÷ cap` from
  the measured time gives ≈1.3 s at 2M, 3.3 s at 1M, 6.5 s at 500K, 9.8 s at
  200K and 16.7 s at 100K. It scales with duration (progress polling and
  connection setup amortised over a longer run), so the overhead is not a
  fixed tax you can add once.

**Choosing a cap from "don't saturate my link":** you cannot measure the
user's bandwidth reliably from inside a download. Ask for one number — or,
if the user declines, propose a cap and state the reasoning (e.g. "`--limit 2M`,
about a sixth of a typical 100 Mbit line"). Do not silently pick a value.

### 5. Raw aria2c, when you need it

```powershell
aria2c -x16 -s16 -k1M --file-allocation=none --continue=true `
  --dir="<dir>" --out="<name>" --console-log-level=warn `
  --summary-interval=0 --show-console-readout=false `
  --max-download-limit=2M --checksum=sha-256=<hex> --check-integrity=true `
  "<url>"
```

`--show-console-readout=false` matters: the default progress line is a
**redrawn** line (`[#b52763 112KiB/15MiB(0%) CN:1 DL:126KiB ETA:2m]`) that
cannot be parsed reliably. To watch progress from a raw run, enable RPC and poll
`aria2.tellStatus` instead.

## Exit Codes

Codes 0–32 come from aria2. **64 / 69 / 70 / 71 are the wrapper's own**, above
aria2's range, so they cannot be confused with a download result.

| Code | Source | Meaning | Retry? |
|---|---|---|---|
| 0 | aria2 | success | — |
| 1 | aria2 | unknown error (also: proxy unreachable — measured) | maybe |
| 2 | aria2 | timeout (argparse also uses 2 for bad CLI shape) | ✅ |
| **3** | aria2 | **resource not found (404)** | ❌ |
| 4 | aria2 | max-file-not-found exceeded | ❌ |
| 5 | aria2 | below minimum speed | ✅ |
| 6 | aria2 | network problem | ✅ |
| **8** | aria2 | **cannot resume (no Range support)** | ✅ full restart |
| 9 | aria2 | not enough disk space | ❌ |
| 11 | aria2 | duplicate download | ❌ |
| **13** | aria2 | **file already exists** (needs `--continue=false`) | ❌ |
| 18 | aria2 | cannot create directory | ❌ |
| 19 | aria2 | DNS resolution failed | ✅ |
| 22 | aria2 | HTTP protocol error | maybe |
| 24 | aria2 | HTTP auth failed | ❌ |
| **28** | aria2 | **option error** (bad flag, `-x` > 16) | ❌ |
| 29 | aria2 | 503 service unavailable | ✅ |
| **32** | aria2 | **checksum mismatch** — raw **keeps** the file, the wrapper deletes it | ❌ |
| **64** | wrapper | unusable digest (empty / not 64 hex / placeholder), raised before download | ❌ fix the digest |
| **69** | wrapper | `aria2c` not found, or the given path is not runnable, before download | ❌ |
| **70** | wrapper | daemon not running / not reachable | ❌ start it |
| **71** | wrapper | file to verify does not exist | ❌ |

`64` and `69` are raised **before any download starts**, so a malformed digest
or a bad binary path costs no bandwidth. An **empty** digest is refused too:
`--sha256 ""` used to skip verification silently and exit 0.

Full table with all 33 aria2 codes: `references/errors.md`.

## Common Mistakes

| Symptom | Reality |
|---|---|
| "16 connections configured but only 1 is used" | `-k` missing; default `--min-split-size=20M` blocks splitting under 40 MB |
| `-x 32` → exit 28 | Hard ceiling is 16; the wrapper clamps instead |
| `--proxy …` → exit 28, `--proxy-method` mentioned | Long-option prefix collision; aria2c has **no** `--proxy`. Use `--all-proxy` |
| `-H "X: y"` → "Failed to parse command-line options" | `-H` is not an aria2c short option; use `--header=` |
| `--sha256 abc` → exit 28 in older versions | Fixed: the wrapper now validates first and returns **64** |
| raw rerun produced `file.tar.1.gz` | Only without `--continue`; with it the file is reported complete |
| `--no-rename` still exits 0 | It needs `--continue=false` too; the wrapper now sets it |
| Checksum failed but a 20 GB file remains (raw path) | aria2 keeps it on exit 32; the wrapper deletes it |
| A 40-byte `.aria2` stub remains after a failed checksum | Harmless; does not poison a later run (verified) |
| `remainingTime` missing from tellStatus | Not in the default field set; compute `(total-completed)/speed` |
| Reported ETA keeps going up | Progress comes from RPC, not the console; the console line is unparseable |
| Download "finished" but the file is 0 bytes | `.aria2` control file without data — a preallocated stub; check `completedLength` |
| `--limit 100K` took far longer than `size ÷ 100K` | The cap is a ceiling, not a guarantee: achieved throughput is ~90 % of it and the shortfall plus scaling setup time is what you are seeing. See section 4 |

## Never Do This

- ❌ Omit `-k` and then conclude aria2 is slow
- ❌ Pass `-x` above 16 to raw aria2c
- ❌ Use `--proxy` (only `--all-proxy` exists; `--proxy` is a prefix collision)
- ❌ Assume `--sha256` / `--limit` / `--no-rename` exist in raw aria2c — they don't
- ❌ Trust exit 0 alone when the publisher provides a checksum
- ❌ Hash the file you just downloaded and "verify" against that
- ❌ Invent a SHA-256 — get it from the publisher or ask the user
- ❌ Call an unverified download "verified"
- ❌ Leave a checksum-failed 20 GB file on disk (the wrapper path handles it)
- ❌ Parse the console progress line
- ❌ Delete `.aria2` while a download is unfinished
- ❌ Put options after the URL when going through a `REMAINDER`-style wrapper

## Reference Files

Load only when needed:

- `references/errors.md` — all 33 aria2 exit codes, option ranges, the
  JSON-RPC surface, and the `system.multicall` token rule
- `scripts/aria2cli.py` — the wrapper (dl / check / verify / daemon / add /
  batch / ls / wait)
