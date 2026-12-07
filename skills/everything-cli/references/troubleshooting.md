# Zero-Result Triage, Junctions & Fallbacks

Companion to `SKILL.md` for the moment an `es.exe` query returns nothing (or prints its
usage text). All measurements were taken on this machine: ES 1.1.1.39 / Everything
1.4.1.1032, es.exe at `C:\Users\Anicomig\Instructions\bin\es.exe`.

## The 6-step triage

Run these **in order** before telling the user "not found".

1. **`es.exe -help`** — ground truth for switch names and arity on this machine.
   Everything below is documented there; anything absent is either a no-op or a usage error.
2. **Quoting** — one quoted multi-term string is a literal phrase, not an AND.
   `es.exe "ext:md dm:today"` → 0; `es.exe ext:md dm:today` → 114.
3. **Recursion switch** — `-path` = tree, `-parent` = direct children,
   `-parent-path` = the **parent** of the given path.
4. **Numeric flags** — `-n` / `-o` / `-timeout` take bare integers.
   A keyword there aborts the run: `Error 4: Invalid integer parameter: <token>`.
5. **Reparse points** — is the path a junction/symlink? See below.
6. **Tool-level failure** — usage text or a sandbox refusal means the command never ran
   the search. Change tool/arguments; do not repeat the same call.

## Why a junction path returns 0 (and exit code 0)

Everything stores the **resolved target path** of every indexed entry. A junction (or
symlink) is an NTFS reparse point: the link node may be indexed, but its children are
never indexed under the link path. A query through the link path matches nothing and
exits successfully — the most dangerous kind of zero.

Measured 2026-11-29:

```text
es.exe -parent "C:\Users\Anicomig\.dsh\skills" "*"   → 0 direct children
es.exe -parent "F:\Users\Anicomig\.dsh\skills"  "*"   → 22 skill folders
```

### Detect the link

```powershell
foreach ($d in @("C:\Users\Anicomig\.dsh", "F:\Users\Anicomig\.dsh")) {
  Write-Output "=== $d ==="
  Write-Output "  Test-Path: $(Test-Path $d)"
  if (Test-Path $d) {
    $i = Get-Item $d -Force
    Write-Output "  Attributes: $($i.Attributes)"
    Write-Output "  LinkType: $($i.LinkType)  Target: $($i.Target)"
  }
}
```

Output:

```text
=== C:\Users\Anicomig\.dsh ===
  Test-Path: True
  Attributes: Directory, ReparsePoint
  LinkType: Junction  Target: F:\Users\Anicomig\.dsh
=== F:\Users\Anicomig\.dsh ===
  Attributes: Directory          ← the real directory
```

`Test-Path` is True for both — only `Attributes` / `LinkType` / `Target` reveal the link.

### Resolve and re-run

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
```

```bash
# same query, real path
es.exe -parent "F:\Users\Anicomig\.dsh\skills" "*"
```

### Other link probes

- `cmd /c dir /al "C:\Users\Anicomig"` — lists junctions/symlinks in a folder.
- `fsutil reparsepoint query "C:\Users\Anicomig\.dsh"` — prints the reparse tag.
- The link node itself may appear in the index (`es.exe /ad -r "dsh"`), but never its
  children under the link path.

## Fallback ladder

| Situation | Symptom | Action |
|---|---|---|
| Unknown switch (`-filter`, `-recursive`, typos) | es.exe prints its **usage text**, nothing searched | Re-read `es.exe -help`; use the portable query syntax `path:<dir>` / `parent:<dir>` instead of a non-existent flag; or enumerate with `Get-ChildItem` |
| Sandbox / harness refuses the call | the tool returns a refusal message, not an es.exe error | Do **not** re-issue the same command — fall back to glob/read or `Get-ChildItem`, and quote the original refusal verbatim in the report |
| Everything not running | exit code 8 | Start `Everything.exe`, then retry |
| Junction / symlink path | 0 results, exit 0 | `Get-Item -Force` → `Target` → re-run against the target |
| Everything indexed but the file is missing | 0 results | Confirm the drive is indexed in Everything; then enumerate with `Get-ChildItem` |

Filesystem fallbacks:

```powershell
# every settings.json under a root
Get-ChildItem -Path 'C:\Users\me\.dsh' -Recurse -Filter 'settings.json' -File |
  Select-Object -ExpandProperty FullName

# direct subdirectories
Get-ChildItem -Path 'F:\Users\Anicomig\.dsh\skills' -Directory |
  Select-Object -ExpandProperty Name

# every skill folder that contains a SKILL.md
Get-ChildItem -Path 'F:\Users\Anicomig\.dsh\skills' -Directory |
  Where-Object { Test-Path (Join-Path $_.FullName 'SKILL.md') } |
  Select-Object -ExpandProperty Name
```

Always report the **absolute path of every hit**, and say that the enumeration came from
`Get-ChildItem` rather than Everything.

## DSH plugin packages

DSH plugins live at `<dsh-home>\profiles\<profile>\node_modules\<package>`.

```powershell
# 1. validate the home — $env:DSH_HOME may be stale, and .dsh is often a junction
$root = $env:DSH_HOME
if (-not $root -or -not (Test-Path $root)) { $root = Join-Path $env:USERPROFILE '.dsh' }
$root = (Get-Item -Force $root).FullName

# 2. list profiles, then packages with their version
Get-ChildItem -Path (Join-Path $root 'profiles\*\node_modules') -Directory -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -in @('dsh-windows-mcp','dsh-computer-use-win') } |
  ForEach-Object {
    $pkg = Get-Content (Join-Path $_.FullName 'package.json') -Raw | ConvertFrom-Json
    [pscustomobject]@{ Path = $_.FullName; Version = $pkg.version }
  }
```

The es.exe attempt for the same goal — it may legitimately return 0 when the `.dsh` home is
a junction:

```bash
es.exe -r "dsh-windows-mcp" /ad -path "C:\Users\Anicomig\.dsh\profiles"
es.exe -r "dsh-computer-use-win" /ad -path "C:\Users\Anicomig\.dsh\profiles"
```

When these return 0, **do not repeat the same command** — switch to the enumeration above
and report the resolved paths plus the `package.json` versions.

## Quick checklist

- [ ] `es.exe -help` consulted for the switches used
- [ ] each condition passed as its own argument (no quoted multi-term phrase)
- [ ] `-n` / `-o` / `-timeout` values are bare integers
- [ ] `-path` vs `-parent` vs `-parent-path` chosen deliberately
- [ ] path checked with `Get-Item -Force` for `LinkType` / `Target` (junction/symlink)
- [ ] query re-run against the resolved real path if a link was found
- [ ] on usage text / sandbox refusal → fallback used, reason reported, original message quoted
