---
name: everything-cli
description: Fast file search on Windows using Everything's es.exe command-line interface; use when the user needs to find files or folders by name, regex, duplicates, or filter by size/date/extension/path, asks to build/debug an es.exe command (-n takes an integer result cap, -r enables regex), or when an es.exe search returns 0 results (quoting trap, wrong recursion switch, or the path is a junction/symlink). Requires Everything (voidtools) running in the background.
allowed-tools: Bash(everything-cli:*), Bash(pwsh:*), Bash(powershell:*)
version: 1.1.0
---

# File Search with Everything CLI (es.exe)

## What This Skill Does

Wraps the `es.exe` command-line tool from [voidtools Everything](https://www.voidtools.com/) to perform instant file searches across all indexed drives on Windows. Everything maintains a real-time index of every file and folder — searches return in milliseconds.

**Mental model:** `es.exe [options] <query>` — flags first, search text last. Everything stores the **real** path of every indexed file, so anything that changes the path string (a junction, a symlink, a mapped drive) changes the answer. See "Zero results? Triage in this order".

## Prerequisites

**Everything must be running.** es.exe communicates with the Everything process via IPC.

### Check if Everything is running

```bash
tasklist | grep -i everything
```

If not running, start it:

```bash
# Try common install locations
"/c/Program Files/Everything/Everything.exe" &
# or
"/d/Everything/Everything.exe" &
# or find it:
find /c /d -name "Everything.exe" -maxdepth 4 2>/dev/null | head -5
```

### Check if es.exe is available

```bash
es.exe -version
```

**If es.exe is not found**, download and install it:

```bash
# Download latest release (x64)
mkdir -p /tmp/es-dl
curl -sL "https://github.com/voidtools/ES/releases/latest" -o /dev/null -w "%{redirect_url}\n"
# Get the actual download URL:
curl -sL "https://api.github.com/repos/voidtools/es/releases/latest" | grep "browser_download_url" | grep "x64"
# Download, extract, and copy to a PATH location:
curl -sL "<url_from_above>" -o /tmp/es-dl/es.zip
cd /tmp/es-dl && unzip -o es.zip
cp es.exe "/c/Users/$USER/AppData/Local/Microsoft/WindowsApps/es.exe"
```

> **Do NOT hardcode** the Everything install path. Different machines install to different locations (`D:\Everything\`, `C:\Program Files\Everything\`, scoop, etc.). Always detect dynamically.

## Quick Start

```bash
# Basic search — find files containing "report"
es.exe "report"

# Limit results
es.exe -n 20 "report"

# JSON output (best for programmatic use)
es.exe -json "report"

# Search by extension
es.exe "ext:pdf"

# Search in a specific folder
es.exe -path "C:\Users\SunZ\Documents" "*.docx"
```

## Parameter Semantics & Common Misuse (read before composing a command)

`es.exe` switches are **fixed-arity flags**. The search text is always the **last positional argument** — never the value of `-n`, `-p`, `-w` or `-i`.

**Ground truth = `es.exe -help`** (ES 1.1.1.39). Verified 2026-11-29. Anything not in help was tested once and is marked ✅ works / ❌ ignored.

| Flag | In `-help`? | Takes | Meaning / limit |
|------|-------------|-------|-----------------|
| `-n <num>`, `-count <num>` | yes | **integer only** | Cap on the number of results |
| `-max-results <int>` | no | **integer** | ✅ works, alias of `-n` |
| `-r <search>`, `-regex <search>` | yes | **one pattern** | Regex mode. Note the arity: it **consumes the next token**. A further positional arg is AND-ed on top |
| `-o <int>`, `-offset <int>` | no | **integer** | ✅ works, skips the first N results |
| `-p`, `-match-path` | yes | nothing | Match against the **full path + filename**; not a "name filter" and not "print" |
| `-w`, `-ww`, `-whole-word` | yes | nothing | Whole-word match |
| `-i`, `-case` | yes | nothing | Case-sensitive match |
| `-path <dir>` | yes | one directory | **Recursive**: that folder tree, subfolders included |
| `-parent-path <dir>` | yes | one directory | **The PARENT of that dir** (still recursive). NOT "no subfolders" |
| `-parent <dir>` | yes | one directory | Entries whose parent == that dir → **direct children only** |
| `/ad` | yes | nothing | **Folders only** (the real directory filter) |
| `/a-d` | yes | nothing | **Files only** |
| `-sort <name>[-ascending\|-descending]` | yes | one value | Official sort. name∈name/path/size/extension/date-created/date-modified/date-accessed/attributes/... |
| `-sort-<name>-<dir>` | no | nothing | ✅ works, e.g. `-sort-name-ascending`. Identical results to `-sort name-ascending` |
| `-d` | **no** | — | ❌ **NOT a directory filter on ES 1.1.1.39.** Silently parsed as an extra display column (`"column_d":null`); results unfiltered, exit 0. **Use `/ad`.** Other/older es.exe builds *do* accept `-d` as "directories only" — check your `es.exe -help`; if it lists `-d`, `es.exe -d -r "<name>"` is the equivalent form |
| `-filter` | **no** | — | ❌ Does not exist in any es.exe build. An unrecognized switch makes es.exe print its **usage text** and search nothing |

### Hard rules

1. **`-n` only ever receives an integer.** A keyword there fails immediately, before any search runs:
   ```bash
   es.exe -p -n wincu "x"        # ❌ Error 4: Invalid integer parameter: wincu
   es.exe -n 20 "wincu"          # ✅ the keyword stays positional
   ```
   Adding or removing `-path` does not change this — the error comes from `-n` alone.
2. **Regex / substring search needs `-r`.** `-r` takes its pattern as the argument, so it does not need a trailing positional query.
   ```bash
   es.exe -r "\.md$"             # ✅ regex mode, pattern given to -r
   es.exe "\.md$"                # ❌ no -r → literal text, returns nothing
   es.exe -r "\.md$" "总体方案"   # ✅ both AND-ed: regex AND positional keyword
   ```
   Verified: `-r "\.md$"` alone matched; the same string **without** `-r` returned 0 hits (regex metacharacters treated literally).
3. **Directories vs files use the DIR-style filters, NOT `-d`:**
   ```bash
   es.exe /ad -r "wincu"         # ✅ folders only (ES 1.1.1.39)
   es.exe /a-d -r "wincu"        # ✅ files only
   es.exe -d -r "wincu"          # ❌ on ES 1.1.1.39 -d is not in help and does not filter
   ```
   Verified partition: `/ad` 1 + `/a-d` 1 = 2 total, while `-d` returned all 2 (no filtering).
4. **`-p` and `-n` do not compose into a name filter.** `es.exe -p -n wincu -path ...` still dies with `Error 4`, and `es.exe -r -p "wincu"` can return nothing even when `es.exe -r "wincu"` has hits. Use `-p` only when you deliberately want the pattern matched against the full path.
5. **Scope first, then name** — restrict with `-path`, then pass the name positionally:
   ```bash
   es.exe -path "C:\Users\Anicomig\.dsh" -r "workspace-gate"
   es.exe /ad -r -path "C:\Users\Anicomig\.dsh" "workspace-gate"
   ```
6. **es.exe does NOT follow reparse points.** Everything indexes the **real** target path, so a search through a junction/symlink path returns **0 with exit code 0** — silently. Detect the link with `Get-Item -Force` and re-run against the resolved `Target` (details in the junction section below).
7. **Never invent switches** (`-filter`, `-recursive`, `-depth`…). Check `es.exe -help`; if es.exe prints usage text instead of results, the switch was rejected — switch to the documented equivalent or to the filesystem fallback, do not repeat the same command.

### Verified failure chain (do not repeat)

```text
es.exe -p -n wincu -path 'C:\...\profiles\web'  → Error 4: Invalid integer parameter: wincu  (exit 1)
es.exe -p -n wincu                              → Error 4: Invalid integer parameter: wincu  (exit 1)
es.exe -r -p "wincu"                            → (no output)
es.exe /ad -r "wincu"                           → ✅ folders under F:\Users\Anicomig\.mnemon\...
```

### ⚠️ "List the direct children of this folder" — the highest-value recipe

This is the case that most often goes wrong, because `-parent-path` **reads** like
"parent path" but means "search in the PARENT of the path you pass".

```bash
# ✅ direct children of one folder, no recursion
es.exe -parent "F:\Users\Anicomig\Documents\workspace" "*"

# ✅ same thing via query syntax
es.exe "parent:F:\Users\Anicomig\Documents\workspace"
es.exe "infolder:F:\Users\Anicomig\Documents\workspace"

# ❌ WRONG — this searches F:\Users\Anicomig\Documents recursively
es.exe -parent-path "F:\Users\Anicomig\Documents\workspace" "*"
```

Measured 2026-11-29 on this machine. **These counts drift as files change** — the *ratio*
is the invariant to remember, not the number.

| Command | Result count | Meaning |
|---|---|---|
| `-parent <workspace>` | small (23–24) | exact direct children |
| `parent:<workspace>` / `infolder:<workspace>` | same as `-parent` | identical, via query syntax |
| `-path <workspace>` | tens of thousands | recursive |
| `-parent-path <workspace>` | ~126000, **equal to** `-path F:\Users\Anicomig\Documents` | one level **up** |
| `-parent-path <workspace>\` (trailing `\`) | same as above | trailing `\` changes nothing |

Sanity check: `-parent <workspace> /ad` (folders) + `-parent <workspace> /a-d` (files)
= `-parent <workspace> "*"`. That partition held exactly at every measurement.

Before sending a command, self-check: every `-n` / `-o` value is a bare number;
**each condition is its own argument** (never one quoted blob); `-r` carries the pattern;
`/ad` or `/a-d` for the file/folder split. Full flag table and failure cases:
[references/parameter-semantics.md](references/parameter-semantics.md).

## ⚠️ Zero results? Triage in this order

A `0` from es.exe is **not** proof that the folder is empty. Run through these steps before
reporting "not found".

1. **Re-read the switch semantics against `es.exe -help`** (ground truth on this machine:
   ES 1.1.1.39). Check the arity of every flag you used and confirm the switch exists.
   ```bash
   es.exe -help
   ```
2. **Check the quoting rules** — one quoted multi-term string becomes a literal phrase
   (`es.exe "ext:md dm:today"` → 0). Pass each condition as its own argument.
3. **Check the recursion switch** — `-path` (recursive tree) vs `-parent` (direct children)
   vs `-parent-path` (the **parent** of your path!). See the recipe above.
4. **Check the numeric flags** — `-n` / `-o` / `-timeout` take bare integers only; a keyword
   there aborts the run with `Error 4: Invalid integer parameter: <token>`.
5. **Check whether the path is a junction / symlink / reparse point** — the most common
   silent-0 cause. See the next section.
6. **If es.exe printed usage text, or the sandbox/harness refused the call** — do **not**
   re-issue the same command. Switch to the documented equivalent or to the filesystem
   fallback (Get-ChildItem / glob / read) and say so in the report.

### 🔗 Junction / symlink directories (reparse points) — the silent 0

Everything's index stores the **resolved target path** of every file and folder. A junction
(or symlink) is an NTFS reparse point: the link node itself may appear in the index, but its
**children are never indexed under the link path**. Searching the link path therefore returns
**0 results and exit code 0** — no error, no warning, no output at all.

Measured 2026-11-29 on this machine:

```text
es.exe -parent "C:\Users\Anicomig\.dsh\skills" "*"   → 0 direct children  (silent!)
es.exe -parent "F:\Users\Anicomig\.dsh\skills"  "*"   → 22 skill folders  ✅
```

`C:\Users\Anicomig\.dsh` is a **junction** to `F:\Users\Anicomig\.dsh`; Everything indexed
the F: path only.

**Step 1 — detect the link (PowerShell):**

```powershell
$i = Get-Item -Force 'C:\Users\Anicomig\.dsh'
$i.Attributes   # Directory, ReparsePoint
$i.LinkType    # Junction   (or SymbolicLink / HardLink)
$i.Target      # F:\Users\Anicomig\.dsh
```

`Test-Path` is True for both the link and the target, so existence checks do not reveal the
problem — only `Attributes`/`LinkType`/`Target` do.

**Step 2 — resolve the real path and re-run the same query against it:**

```powershell
function Get-RealPath([string]$p) {
  $i = Get-Item -Force $p -ErrorAction SilentlyContinue
  if (-not $i) { return $p }
  if ($i.LinkType -eq 'SymbolicLink' -and -not [IO.Path]::IsPathRooted($i.Target)) {
    return (Resolve-Path (Join-Path (Split-Path $p) $i.Target)).Path
  }
  if ($i.LinkType) { return $i.Target }
  return $i.FullName
}

$real = Get-RealPath 'C:\Users\Anicomig\.dsh\skills'   # → F:\Users\Anicomig\.dsh\skills
```

```bash
# ✅ same query, resolved path — now it works
es.exe -parent "F:\Users\Anicomig\.dsh\skills" "*"
```

**Other ways to spot a link:**

- `cmd /c dir /al "C:\Users\Anicomig"` — lists junctions/symlinks in a directory.
- `fsutil reparsepoint query "C:\Users\Anicomig\.dsh"` — prints the reparse tag.
- Everything *does* index the link node itself, so `es.exe /ad -r "dsh"` may show
  `C:\Users\Anicomig\.dsh` as a folder — but never its children under that path.

**Hard rule:** before you conclude "the folder is empty / does not exist", prove the path is
not a reparse point, then re-run the identical query against the resolved target.

## Core Commands

### Basic Search

```bash
# Simple text search (matches filename)
es.exe "keyword"

# Multiple conditions (AND) — pass them as SEPARATE arguments, NOT as one quoted string
es.exe ext:md dm:today          # ✅ 114  (ext:md AND dm:today)
es.exe "ext:md dm:today"        # ❌ 0    — quoting makes Everything match one literal phrase

# OR search — the | operator works inside one quoted term
es.exe "report|zhihu"           # ✅ 3017 = 2981 + 36

# Exclude — ! goes on a plain NAME term, passed as its own argument
es.exe git '!hub'               # ✅ 9913 (down from git = 12047)
es.exe "linux !windows"         # ❌ whole string quoted → literal phrase, 0
```

> ### ⚠️ Two independent quoting rules — the usual cause of a bogus 0
>
> **1. Quoting a multi-term string turns it into a literal PHRASE, not an AND.**
> `es.exe` joins positional args with spaces anyway, so quoting adds phrase semantics
> on top:
>
> ```text
> es.exe git hub                 → 2134   ✅ space = AND
> es.exe "git hub"               → 0      ❌ literal phrase "git hub"
> es.exe ext:md dm:today         → 114    ✅
> es.exe "ext:md dm:today"       → 0      ❌
> ```
>
> So: **pass each condition as its own argument**; quote only a single term that
> genuinely contains spaces or an operator (`|`).
>
> **2. `!` exclusion only works on a plain name term, not on a `key:` clause.**
>
> ```text
> es.exe git '!hub'                 → 9913  ✅ excluded
> es.exe ext:md '!node_modules'     → 66537 ❌ unchanged, negation silently ignored
> ```
>
> Verify any exclusion with `-get-result-count` against the un-negated count before
> trusting it. When a 0 appears, check these two rules first.

### Search Modifiers

```bash
# Case sensitive
es.exe -i "ABC"

# Whole word match
es.exe -w "report"

# Match full path (not just filename)
es.exe -p "documents\report"

# Regex mode
es.exe -regex "report[0-9]+"

# Direct children of one folder (see the warning section above)
es.exe -parent "C:\Projects" "*"
```

**`-p` matches the whole path string, so a filename keyword usually still matches** — every hit's full path ends with its filename. `es.exe -p "总体方案"` did return `..._research\00-总体方案.md`. The real distinction is that `-p` lets you match on *directory* components (e.g. `-p "dsh-voice-xiaoxi"`).

### Name / substring search (files *and* folders)

```bash
# ✅ name fragment via regex/substring mode; the keyword stays POSITIONAL, never in -n
es.exe -r "wincu"                     # files + folders whose name matches
es.exe -r "wincu" -n 50               # ✅ -n takes an integer cap (result count)
es.exe -r "wincu" /ad                 # ✅ folders only   (ES 1.1.1.39)
es.exe -r "wincu" /a-d                # ✅ files only
es.exe -d -r "wincu"                  # folders only on builds whose -help lists -d
es.exe -r "wincu" -p                  # match the fragment anywhere in the full path

# ❌ never pass the name to -n
es.exe -r -n wincu                    # ❌ Error 4: Invalid integer parameter: wincu
```

Report the **absolute paths** of the hits (add `-path-column` / `-full-path-and-name` if the
default output truncates), e.g.

```bash
es.exe -r "wincu" /ad -full-path-and-name
```

### Filtering by Type

```bash
# Folders only
es.exe /ad "project"

# Files only
es.exe /a-d "config"

# By extension (search syntax)
es.exe "ext:py;js;ts"
```

> ⚠️ **The `pic:` / `video:` / `audio:` / `doc:` / `exe:` / `zip:` type macros are
> unreliable — do not rely on them.** On this machine (ES 1.1.1.39 / Everything
> 1.4.1.1032) **every one of them returns 0**, and some make the query hang, even
> though the index is fine (`ext:png` → 141847, `ext:jpg` → 8609). They depend on
> Everything's Filters/type configuration, which is empty here. **Use `ext:` lists
> instead**, which are verified to work:
>
> ```bash
> es.exe "ext:jpg;jpeg;png;gif;bmp;webp"            # 160675 — images
> es.exe "ext:mp4;mkv;avi;mov"                       # 1221   — video
> es.exe "ext:mp3;wav;flac;m4a"                      # audio
> es.exe "ext:pdf;doc;docx;xls;xlsx;ppt;pptx"        # 1482   — documents
> ```
>
> Always add `-timeout 3000` when trying an unfamiliar macro — a bad one blocks.

### Filtering by Size

```bash
# Single condition — quoting is harmless here
es.exe "size:>100mb"              # 5012 (identical with or without quotes)
es.exe "size:1mb..10mb"           # 83549

# Multiple conditions — do NOT wrap the whole thing in one pair of quotes
es.exe size:>1gb sizedupe:        # ✅ 181
es.exe "size:>1gb sizedupe:"      # ❌ 0 — became a literal phrase

# Size constants (verified against real files)
es.exe "size:huge"        # 16MB - 128MB  (max hit measured = 134217728 = exactly 128MB)
es.exe "size:gigantic"    # > 128MB       (min hit measured = 134285611)
```

### Filtering by Date

```bash
# Modified today
es.exe "dm:today"

# Modified this week
es.exe "dm:thisweek"

# Created in a date range
es.exe "dc:2024-01-01..2024-12-31"

# Accessed yesterday
es.exe "da:yesterday"
```

### Display Options

```bash
# Show size
es.exe -size "largefile"

# Show modification date
es.exe -date-modified "report"

# Show all columns
es.exe -size -date-modified -date-created -extension "report"

# Highlight matches
es.exe -highlight "report"
```

### Sorting

```bash
# Sort by size (largest first)
es.exe -sort-size-descending -size "*.mp4"

# Sort by date modified (newest first)
es.exe -sort-date-modified-descending -date-modified "*"

# Sort by name (ascending)
es.exe -sort-name-ascending "report"
```

### Path-based Search

```bash
# Search within a specific path (includes subfolders) — recursive
es.exe -path "C:\Projects" "*.py"

# Direct children of one folder only, no subfolders ← use this for "list this dir"
es.exe -parent "C:\Projects" "*"

# ⚠️ -parent-path is NOT "no subfolders". It searches the PARENT of the path you give:
#    -parent-path "C:\Projects\myapp"  ≡  -path "C:\Projects"   (recursive)
es.exe -parent-path "C:\Projects\myapp" "*.py"

# Portable equivalents (pure search syntax, accepted by every Everything version)
es.exe "path:C:\Projects *.py"                 # recursive
es.exe "parent:C:\Projects"                    # direct children only
```

> **Do not use `-parent-path` to mean "non-recursive".** Per local `es.exe -help`:
> `-parent-path <path>` = "Search for subfolders and files in the **parent of** path."
> The non-recursive switch is **`-parent`** = "Search for files with the specified parent
> path." Measured 2026-11-29: `-parent-path <workspace>` and `-path F:\Users\Anicomig\Documents`
> always returned the **same** count (126764 in the final run), while `-parent <workspace>`
> returned only the direct children (23–24). Query-syntax equivalents of `-parent` are
> `parent:<dir>` and `infolder:<dir>` — both matched `-parent` exactly. A trailing backslash
> changes nothing, so this is real semantics, not a path-parsing quirk.

### Count and Size

```bash
# Get result count only
es.exe -get-result-count "report"

# Get total size of all matching files
es.exe -get-total-size "*.log"
```

### Export Results

```bash
# Export to JSON
es.exe -export-json "results.json" "report"

# Export to CSV
es.exe -export-csv "results.csv" -size -date-modified "report"

# Export to TXT (one path per line)
es.exe -export-txt "results.txt" "report"

# Export without header row
es.exe -no-header -export-csv "results.csv" "report"
```

## JSON Output Format

When using `-json`, add display flags to include extra fields:

```bash
# Basic JSON (filename only)
es.exe -json "report"
# [{"filename":"C:\\path\\to\\file.txt"}]

# Full JSON with metadata
es.exe -json -size -date-modified -date-created -extension "report"
# [{"filename":"C:\\path\\file.txt","size":12345,"date_modified":133572776652382586,"date_created":...,"extension":".txt"}]
```

> **Note:** `date_modified` and `date_created` are Windows FILETIME values (100-nanosecond intervals since 1601-01-01). Convert with: `datetime(1601,1,1) + timedelta(microseconds=filetime/10)`

## Fallbacks when es.exe cannot answer

Use these when es.exe is unusable for the step — and **state in the report which fallback you
used and why**. Never silently swap tools, and never re-run the same failing command.

| Situation | What you see | Fallback |
|---|---|---|
| Unknown switch (`-filter`, typo) | es.exe prints its **usage text**, no results | Re-check `es.exe -help`; use the documented equivalent (e.g. `path:`/`parent:` query syntax instead of a non-existent flag) |
| Sandbox / harness refuses the call | the tool returns a refusal message (not an es.exe error) | Do **not** retry the same command — switch to glob/read or `Get-ChildItem`, and **quote the original refusal verbatim** in your report so the user can diagnose the backend |
| Everything not running | exit code 8 | Start `Everything.exe`, then re-run |
| Path is a junction/symlink | 0 results, exit 0 | Resolve with `Get-Item -Force` (`LinkType`/`Target`) and re-run against the real path |
| es.exe finds nothing in a directory that clearly has files | 0 results | `Get-ChildItem -Recurse` enumeration (see below) |

Filesystem fallback (PowerShell):

```powershell
# All settings.json under a root, with full paths
Get-ChildItem -Path 'C:\Users\me\.dsh' -Recurse -Filter 'settings.json' -File |
  Select-Object -ExpandProperty FullName

# Direct subdirectories of one folder
Get-ChildItem -Path 'F:\Users\Anicomig\.dsh\skills' -Directory |
  Select-Object -ExpandProperty Name
```

Output the **absolute path of every hit**, and mention that the enumeration came from
`Get-ChildItem` rather than Everything.

## DSH plugin directories (profiles\<profile>\node_modules)

DSH plugin packages are installed as npm packages under `<dsh-home>\profiles\<profile>\node_modules`.
Two rules make this reliable:

1. **Do not trust `$env:DSH_HOME` blindly** — it can point at a stale or moved folder, and the
   `.dsh` home is frequently a **junction** to another drive. Validate and resolve it:
   ```powershell
   $root = $env:DSH_HOME
   if (-not $root -or -not (Test-Path $root)) { $root = Join-Path $env:USERPROFILE '.dsh' }
   $root = (Get-Item -Force $root).FullName   # a junction home resolves to its target
   ```
2. **When es.exe returns 0 hits, switch to enumeration instead of repeating the command:**
   ```powershell
   Get-ChildItem -Path (Join-Path $root 'profiles\*\node_modules') -Directory -ErrorAction SilentlyContinue |
     Where-Object { $_.Name -in @('dsh-windows-mcp','dsh-computer-use-win') } |
     ForEach-Object {
       $pkg = Get-Content (Join-Path $_.FullName 'package.json') -Raw | ConvertFrom-Json
       [pscustomobject]@{ Path = $_.FullName; Version = $pkg.version }
     }
   ```
   Report the **full path** of each package and the **version** from its `package.json`.

The es.exe attempt for the same thing (it can legitimately return 0 when the `.dsh` home is a
junction — see the junction section):

```bash
es.exe -r "dsh-windows-mcp" /ad -path "C:\Users\Anicomig\.dsh\profiles"
es.exe -r "dsh-computer-use-win" /ad -path "C:\Users\Anicomig\.dsh\profiles"
```

## Common Patterns

### Find large files eating disk space

```bash
es.exe -n 50 -sort-size-descending -size "size:>100mb"
```

### Find recently modified files in a project

```bash
es.exe -path "C:\Projects\myapp" -date-modified -sort-date-modified-descending -n 20 "ext:py;js;ts;vue"
```

### Find duplicate files

`dupe:` must be **glued to the name** — `dupe:<term>`. A space after the colon returns 0.

```bash
# Duplicate by name — colon directly followed by the term
es.exe "dupe:zhihu"          # ✅ 18 hits
es.exe "dupe: zhihu"         # ❌ 0 hits (space breaks it)

# Combine with the DIR-style filters to separate folders from files
es.exe /a-d "dupe:zhihu"     # ✅ 8 duplicate files
es.exe /ad  "dupe:zhihu"     # ✅ 10 duplicate folders

# Duplicates by size
es.exe "sizedupe:"           # ✅ works on its own
es.exe "dupe: sizedupe:"     # ❌ 0 hits — the two do not compose
```

### Find empty folders

```bash
es.exe "empty:"
```

### Find files by content

```bash
# WARNING: content search is slow — combine with other filters first
es.exe "ext:log dm:today content:ERROR"
```

### Find files with non-ASCII names

```bash
es.exe -regex "[^\x00-\x7f]"
```

## Error Levels

| Code | Meaning |
|------|---------|
| 0 | Success |
| 4 | Expected argument missing or invalid for a switch (e.g. non-integer passed to `-n`) |
| 5 | Failed to create export file |
| 6 | Unknown switch |
| 7 | Failed to send IPC query to Everything |
| 8 | Everything not running |
| 9 | No results found (with `-no-result-error`) |

**If error code is 8**: Everything is not running. Start it first.
**If error code is 4**: read the message — it names the offending flag (e.g. `Invalid integer parameter: wincu` means a keyword was passed to `-n`). Fix the argument, do not just drop the flag blindly.
**If error code is 6** / usage text: the switch does not exist — check `es.exe -help`, or use the portable query-syntax equivalent (`path:`, `parent:`).

## Best Practices

1. **Always limit results** with `-n` when searching broad terms. Everything indexes millions of files.
2. **Use JSON for programmatic processing** — `-json` output is clean and parseable.
3. **Combine filters** — put size/date/path filters before content searches.
4. **Quote paths with spaces** — `es.exe -path "C:\Program Files" "*.exe"`.
5. **Use `-get-result-count` first** to gauge result volume before full output.
6. **For large exports**, use `-export-json` or `-export-csv` to write directly to file instead of stdout.
7. **Never pass text to `-n` / `-o`** — they parse integers only; the name/keyword is always the last positional argument.
8. **A 0 result is not a verdict** — check quoting, recursion switch and junction/reparse-point status before declaring a path empty.
9. **Never re-run a command that failed for a non-transient reason** (unknown switch, sandbox refusal) — switch to the fallback and report why.

## References

* **Parameter semantics & misuse cases** — [references/parameter-semantics.md](references/parameter-semantics.md)
* **Zero-result triage, junctions & fallbacks** — [references/troubleshooting.md](references/troubleshooting.md)
* **Search syntax** — [references/search-syntax.md](references/search-syntax.md)
* **All CLI options** — [references/options-reference.md](references/options-reference.md)
* **Practical examples** — [references/practical-examples.md](references/practical-examples.md)
