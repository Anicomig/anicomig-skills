# es.exe Parameter Semantics & Common Misuse

Ground truth is **`es.exe -help`** (ES 1.1.1.39). Everything below marked ✅/❌ was
measured on 2026-11-29. Nearly every "es.exe returns nothing" report traces back to
one of five causes: a keyword fed to a numeric flag, a missing `-r`, a **quoted
multi-term query**, the wrong recursion switch, or a **junction / symlink path**
(everything indexes the real target path).

## Arity table

| Flag | Arity | Value type | Notes |
|------|-------|-----------|-------|
| `-n <num>`, `-count <num>` | 1 | **integer** | Result cap. Non-integer → `Error 4: Invalid integer parameter: <token>` |
| `-max-results <num>` | 1 | **integer** | ✅ alias of `-n` (not in `-help`, verified) |
| `-o <num>`, `-offset <num>` | 1 | **integer** | ✅ Skip first N results (not in `-help`, verified) |
| `-r <search>`, `-regex <search>` | 1 | **pattern** | **Takes the pattern as its argument.** A further positional arg is AND-ed on |
| `-i`, `-case` | 0 | — | Case sensitive |
| `-w`, `-ww`, `-whole-word`, `-whole-words` | 0 | — | Whole word |
| `-p`, `-match-path` | 0 | — | Match against full path + filename |
| `-prefix` / `-suffix` | 0 | — | ✅ exist, but no effect on the default substring match |
| `-d` | **n/a** | — | ❌ **Not a flag on ES 1.1.1.39.** Silently adds a display column; filters nothing. Other/older builds accept `-d` as "directories only" — check `es.exe -help` first |
| `-filter` | **n/a** | — | ❌ Does not exist in any build. Unknown switch → es.exe prints usage text and searches nothing |
| `/ad` | 0 | — | DIR-style folders-only filter ✅ |
| `/a-d` | 0 | — | Files only ✅ |
| `-path` | 1 | directory | Restrict to that tree, **subfolders included** (documented in `-help` on 1.1.1.39; portable equivalent `path:<dir>`) |
| `-parent-path` | 1 | directory | Restrict to the **parent of** that directory (recursive from one level up). **Not** non-recursive. |
| `-parent` | 1 | directory | Entries whose parent path equals the value — **direct children only** (portable equivalent `parent:<dir>`) |
| `-sort <name>[-ascending\|-descending]` | 1 | value | Official sort syntax |
| `-sort-<field>-<dir>` | 0 | — | ✅ shortcut, e.g. `-sort-name-ascending`; identical results to `-sort` |
| `-timeout` | 1 | integer (ms) | Wait for the Everything database |
| `-instance` | 1 | name | Target Everything instance |

### Positional search text: there can be SEVERAL, and that matters

Anything that is not a flag is **positional search text**. `es.exe` accepts **multiple**
positional arguments and ANDs them. Quoting them into one string changes the semantics
to a **literal phrase**, which is a different (much narrower) search:

```text
es.exe git hub          → 2134    ✅ space between args = AND
es.exe "git hub"        → 0       ❌ one literal phrase "git hub"
es.exe ext:md dm:today  → 114     ✅
es.exe "ext:md dm:today"→ 0       ❌
es.exe ext:mp4 size:>1gb    → 16  ✅
es.exe "ext:mp4 size:>1gb"  → 0   ❌
```

A **single** term may be quoted harmlessly — `"size:>100mb"` = `size:>100mb` = 5012.
Quote only for a lone term needing escaping, or to bundle `|` alternation
(`"report|zhihu"` = 3017 = 2981 + 36 ✅).

## Hard rules with transcripts

### 1. `-n` takes an integer result cap, never a name

```bash
es.exe -p -n wincu -path 'C:\Users\Anicomig\.dsh\profiles\web'
# Error 4: Invalid integer parameter: wincu   [exit 1]

es.exe -p -n wincu
# Error 4: Invalid integer parameter: wincu   [exit 1]   ← same error without -path

es.exe -n 20 "wincu"                          # ✅ correct
```

The parse fails before any search happens, so removing `-path` or narrowing the
folder cannot help — the offending token IS the `-n` value.

### 2. Regex / substring search requires `-r`

```bash
es.exe -r "wincu"                              # ✅ regex/substring mode
es.exe -regex "report[0-9]+"                  # ✅ same, long form
```

Patterns with metacharacters (`[]`, `()`, `|`, `\d`, `^`, `$`, `.*`) only work
under `-r` / `-regex`; without it Everything treats them as literal filename text.

### 3. Directory-only search: `/ad` — **`-d` does not exist here**

`-d` is **not** in `es.exe -help` (ES 1.1.1.39) and does **not** filter. It is silently
swallowed as an extra display column, and the exit code stays 0, so it *looks* like it
worked. Proof:

```text
es.exe -json -n 2 -d "everything-cli"
→ [{"filename":"...\\skills\\everything-cli\\","column_d":null}, ...]   ← extra column, file still listed

es.exe /ad  -get-result-count "everything-cli"   → 1
es.exe /a-d -get-result-count "everything-cli"   → 1
es.exe       -get-result-count "everything-cli"   → 2   (1 + 1 = 2 ✅ /ad and /a-d partition correctly)
es.exe -d    -get-result-count "everything-cli"   → 2   ✗ no filtering at all
es.exe -d    -get-result-count "ext:md"           → 66537
es.exe       -get-result-count "ext:md"           → 66537  ✗ identical, -d is a no-op
```

Use the DIR-style attribute filters:

```bash
es.exe /ad  -r "wincu"                         # ✅ folders only
es.exe /a-d -r "wincu"                         # ✅ files only
```

On es.exe builds whose `-help` *does* list `-d`, `es.exe -d -r "wincu"` is the
equivalent "directories only" form — verify per machine before relying on it.

### 4. `-p` is match-path, not a name filter — and does not compose with `-n`

```bash
es.exe -r -p "wincu"                           # (no output) though the entry exists
es.exe -r "wincu"                              # ✅ hits
```

`-p` makes the pattern match the full path + filename. Combining it with `-n` does
**not** produce "names containing X": `-n` still demands an integer and `-p` still
only changes what the pattern is matched against. To filter by name, pass the name
as the positional query.

Measured nuance (2026-11-29): a **filename** keyword usually still matches under `-p`,
because every hit's full path ends with its filename.

```text
es.exe -p "总体方案"        → ...\dsh-voice-xiaoxi\_research\00-总体方案.md   ✅ matched
es.exe -p "dsh-voice-xiaoxi" → many hits (matched on the directory component)   ✅
```

So `-p` is not "keyword stops working"; its real value is matching *directory*
components of the path.

### 5. Scope first, then name

```bash
es.exe -path "C:\Users\Anicomig\.dsh" -r "workspace-gate"
es.exe /ad -r -path "C:\Users\Anicomig\.dsh" "workspace-gate"
```

Put `-path` before the positional query; it is never the search text itself.
Portable alternatives that need no switch: `path:<dir>` (recursive) and
`parent:<dir>` (direct children).

### 6. Recursion: `-path` vs `-parent-path` vs `-parent`

Per `es.exe -help`:

```text
-path <path>         Search for subfolders and files in path.
-parent-path <path>  Search for subfolders and files in the PARENT of path.
-parent <path>       Search for files with the specified parent path.
```

`-parent-path` is the classic trap: it reads like "the parent path I'm scoping to",
but it means "scope to my parent". Measured on `<ws> = F:\Users\Anicomig\Documents\workspace`
(2026-11-29; counts drift with the filesystem, the ratios are what matter):

| Command | Hits | Meaning |
|---|---|---|
| `-parent <ws>` | small (23–24) | direct children only ✅ |
| `parent:<ws>` / `infolder:<ws>` | identical to `-parent` | query-syntax equivalent |
| `-path <ws>` | tens of thousands | recursive |
| `-parent-path <ws>` | ~126000, **== `-path F:\Users\Anicomig\Documents`** | one level up |
| `-parent-path <ws>\` | unchanged | trailing `\` changes nothing |

### 7. Reparse points (junctions / symlinks): es.exe indexes the REAL path

Everything stores the **resolved target path** of every indexed entry. A junction or
symlink is an NTFS reparse point: the link node may be indexed, but its **children are
never indexed under the link path**. Searching the link path therefore returns

```text
es.exe -parent "C:\Users\Anicomig\.dsh\skills" "*"   → 0 hits, exit 0  (silent!)
es.exe -parent "F:\Users\Anicomig\.dsh\skills"  "*"   → 22 folders ✅
```

`C:\Users\Anicomig\.dsh` is a **junction** to `F:\Users\Anicomig\.dsh`; Everything
indexed the F: path only. A 0 here means "no index entries under this path string",
**not** "the folder is empty".

Detect and resolve (PowerShell):

```powershell
$i = Get-Item -Force 'C:\Users\Anicomig\.dsh'
$i.Attributes    # Directory, ReparsePoint
$i.LinkType     # Junction  (or SymbolicLink)
$i.Target       # F:\Users\Anicomig\.dsh
```

Then re-run the identical query against `$i.Target`. `Test-Path` is True for both the
link and the target, so only `Attributes` / `LinkType` / `Target` reveal the link.
Other probes: `cmd /c dir /al "<parent>"` lists links in a folder;
`fsutil reparsepoint query "<path>"` prints the reparse tag.

## Field notes: the exact failure chain (2026-11-01)

Goal: locate `wincu` (a DSH plugin / MCP package) on disk.

```text
step 62  es.exe -p -n wincu -path 'C:\Users\Anicomig\.dsh\profiles\web'
         → Error 4: Invalid integer parameter: wincu   [exit 1]
step 63  es.exe -p -n wincu
         → Error 4: Invalid integer parameter: wincu   [exit 1]   (dropping -path changed nothing)
step 64  es.exe -r -p "wincu"
         → (no output)
step 65  es.exe /ad -r "wincu"
         → F:\Users\Anicomig\.mnemon\documents\active\wincu-...md
           F:\Users\Anicomig\.mnemon\state\sync\git\mnemon\payload\document...  ✅
```

Lessons: `-n` never holds a keyword · `-r` takes the pattern as its argument · `-p`
matches the full path, so filename keywords still hit · `/ad` is the directory filter
(`-d` does not filter at all — see §3) · a junction path returns a silent 0 (§7).

## Pre-flight checklist before running an es.exe command

1. Every `-n` / `-count` / `-max-results` / `-o` / `-offset` / `-timeout` value is a bare integer.
2. **Multi-condition queries: pass each condition as its OWN argument.** Never wrap the
   whole thing in one pair of quotes — that becomes a literal phrase and usually returns 0.
3. `-r` takes its pattern as the argument; a further positional arg is AND-ed on.
4. `/ad` for folders, `/a-d` for files — **never `-d`** (unless your `-help` lists it).
5. `-path` for recursion, `-parent` for direct children only —
   **`-parent-path` means "search my parent"**.
6. Numeric-looking filters (`size:`, `dm:`, `dc:`, `ext:`) live inside the query string, not as flags.
7. `dupe:` is glued to its term (`dupe:zhihu` ✅), not spaced (`dupe: zhihu` ❌).
8. Path checked with `Get-Item -Force` for `LinkType` / `Target` — junctions and symlinks
   return a silent 0.
9. Any unexpected 0: re-run with `-get-result-count` and drop the quotes first.
10. Never repeat a command that failed for a non-transient reason (unknown switch, sandbox
    refusal) — switch to the filesystem fallback and report why.

## PowerShell-specific notes

- `chcp.com 65001` (or `-json`) keeps non-ASCII output readable.
- `|` inside the search text must be quoted, or use `-argv` on PowerShell 7+.
- `es.exe` is invoked by full path when it is not on `PATH`, e.g.
  `& 'C:\Users\Anicomig\Instructions\bin\es.exe' /ad -r "wincu"`.
- Exit code 1 with an `Error N:` line on stderr means the command never ran a
  search — fix the arguments instead of retrying variants blindly.
- A wall of usage text means the switch was rejected (unknown option) — switch to the
  documented equivalent or to `Get-ChildItem`.
