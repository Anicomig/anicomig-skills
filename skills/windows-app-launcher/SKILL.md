---
name: windows-app-launcher
description: Use when an agent needs to find, list, start, or audit Windows applications, desktop shortcuts, Store/UWP apps, web/PWA apps, user scripts (.lnk/.exe/.cmd/.bat/.vbs/.ps1/.url), or report what launches at logon (Startup folder / Run / scheduled tasks) — especially when the exact path is unknown, when a name has both a native and a web version that must be told apart, or when searching for an installed app by fuzzy or Chinese name.
license: MIT
compatibility: opencode
metadata:
  audience: ai-agents
  workflow: app-discovery-and-launch
  language: powershell
  requires: windows
---

# Windows App Launcher

Find and launch Windows apps and user scripts by name, using **cached JSONL indexes**
instead of re-scanning the system on every call.

## Why this exists (research summary)

The starting point was a document recommending `Get-StartApps` + `explorer.exe shell:AppsFolder\<AUMID>`.
That approach is correct but incomplete. Measured on a real machine (239 Start-Menu apps):

| Data source | Covers | Time |
|---|---|---|
| `Get-StartApps` | Store + Start-Menu apps | **394–1291 ms** (cold 1.3 s) |
| `shell:AppsFolder` (COM) | **same 239 items, zero difference** | **40–400 ms** |
| `.lnk`/`.url` scan + `WScript.Shell` resolve | desktop / Start Menu / Startup shortcuts | 170 ms + 120 ms |
| Registry `App Paths` | installed GUI apps | 40–63 ms |
| `PATH` exe scan | CLI tools (git/python/ffmpeg) | 50–130 ms |
| **Cached JSONL index read** | everything above | **1–4 ms** |

Two conclusions drove the design:

1. **`shell:AppsFolder` replaces `Get-StartApps` as the primary source.** Same coverage,
   ~10x faster, and it returns AUMID *and* classic exe paths in one pass.
2. **A full index costs ~1.4 s once; a cached read costs ~4 ms.** So the data belongs in a
   file, not in a per-run log — but the *log* is still useful as a diagnostic trail.

### Why an index file, not a per-run log

If the agent had to *read a document* to answer "how do I start 微信", it would pay roughly:

| Approach | Cost per query |
|---|---|
| Agent reads pretty-JSON index | **~95,000 tokens** |
| Agent reads Markdown index | **~30,000 tokens** |
| Agent reads compact JSONL index | **~59,000 tokens** |
| Per-run log line (no structure to search) | ~32 tokens, but **cannot answer the question** |
| **This skill: script filters the index, agent sees only hits** | **~150 tokens** |

**Structured index on disk for the script to filter, log only when a run is slow**
(`>= 1500 ms`). Fast runs leave no trace at all.

## Two indexes: apps vs environment

PATH-derived tools and GUI apps are **different kinds of thing**, so they live in
separate indexes and are searched separately.

Measured on this machine before splitting them apart:

| | Count | Share |
|---|---|---|
| Total entries | 1320 | 100% |
| PATH-derived | 883 | **66.9%** |
| Of those, `system32` / `SysWOW64` DLL hosts | 665 | **75% of PATH** |
| Actually useful CLI tools | ~60 | — |

Two-thirds of the index was environment noise, and three-quarters of *that* was system
binaries nobody launches by name. After splitting and excluding system directories:

| | Before | After |
|---|---|---|
| env entries | 890 | **237 (-73%)** |
| system32 entries | 671 | **18** |
| build time | 1733 ms | **1352 ms** |

Now an app search never wades through `agentactivationruntimestarter.exe`, and the
environment index can be built only when a CLI tool is actually wanted.

| Index | Scope | Contents | File |
|---|---|---|---|
| Apps | `-Scope app` *(default)* | GUI apps, shortcuts, Store/UWP, PWA | `cache/apps.jsonl` |
| Environment | `-Scope env` | command-line tools on `%PATH%` | `cache/env.jsonl` |
| Both | `-Scope all` | union | both files |

## Telling a native app from its web/PWA version

This is the question the source material could not answer, and it matters: Edge-installed
web apps land in the Start Menu with the **same name** as the real program.

Example on this machine — all four are genuinely different launch targets:

| Name | Variant | Target |
|---|---|---|
| 抖音 | `native` | `D:\...\Douyin\6.2.0\douyin\douyin.exe` |
| 抖音 | **`web`** | `www.douyin.com-6B43A9D7_pt8tva5bcys20!App` → `https://www.douyin.com/` |
| Komga | `native` | `Komga_fj8s550zp45ee!Komga` |
| Komga | **`web`** | `localhost-79C26135_vy027m4jbta0j!App` → `http://localhost:25600/` |

**The discriminator.** An AUMID string alone cannot tell them apart
(`www.douyin.com-6B43A9D7_...` looks like a package name). The reliable signal is the
package **Publisher**, which for a PWA carries a well-known OID and encodes the host in CN:

```
CN=www.douyin.com, OID.2.25.311729368913984317654407730594956997722=1
```

On this machine exactly **3 of 167 packages** matched — all real PWAs, zero false
positives. The real URL is then read from the package's `AppxManifest.xml`:

```xml
Description="...start-url?https://www.douyin.com/"
```

So the index records `variant` (`native` | `web`), plus `webUrl` and `webHost`.
`.url` shortcuts are also marked `variant=web` with their `URL=` target.

### Intent mapping — decide from what the user said

**Do not ask the user which variant they want.** Read their wording and pass `-Variant`:

| User says | Intent | Command |
|---|---|---|
| "打开抖音" / "open Douyin" / "启动抖音" | native program | `launch-app.ps1 -Query 抖音` *(default is native)* |
| "打开抖音网页版" / "抖音 web" / "open the Douyin web app" / "在浏览器打开抖音" | web / PWA | `launch-app.ps1 -Query 抖音 -Variant web` |
| "抖音有几个版本?" / "show me both" | list both | `search-app.ps1 -Query 抖音 -ShowUrl` |
| "打开 Komga" | native desktop | `launch-app.ps1 -Query Komga` |
| "打开 Komga 网页" | web / PWA | `launch-app.ps1 -Query Komga -Variant web` |

Trigger words for `-Variant web`: 网页 / 网页版 / web / 在线 / PWA / 浏览器 / 网站 /
localhost / URL. Their absence means native — that is the default, so a plain
"打开抖音" needs no flag at all.

If the user names a URL or host explicitly (`www.douyin.com`, `localhost:25600`), match
against `webUrl`/`webHost` instead of guessing:

```powershell
search-app.ps1 -Query localhost -Variant web -ShowUrl
```

**Behaviour:**
- `search-app.ps1` shows both, tagged `[app]` or `[web]`, and `-ShowUrl` prints the URL.
- `launch-app.ps1` **defaults to the native program**; add `-Variant web` for the PWA.
- `-Variant native|web` filters both search and launch.
- When a name has both variants and no `-Variant` is given, the native program wins —
  so the documented default and the user's plain wording agree.

## Quick start

```powershell
# 1. Build / refresh (app scope is enough for normal use)
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/build-index.ps1 -Scope app

# 2. Search
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/search-app.ps1 -Query 微信

# 3. Launch by name (defaults to the native app, not its web version)
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/launch-app.ps1 -Query 微信

# 4. Distinguish web vs native
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/search-app.ps1 -Query 抖音 -ShowUrl
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/launch-app.ps1 -Query 抖音 -Variant web

# 5. CLI tools live in the env scope
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/search-app.ps1 -Query git -Scope env

# 6. Always preview first when unsure
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/launch-app.ps1 -Query qq -DryRun
```

`<skill>` is the directory containing this `SKILL.md`.

## Scripts

| Script | Purpose | Exit codes |
|---|---|---|
| `scripts/build-index.ps1` | Build/refresh. `-Scope app\|env\|all`, `-Force`. | 0 ok, 1 error |
| `scripts/search-app.ps1` | Query with conditions, deduped by name+variant. | 0 found, 2 none, 1 error |
| `scripts/find-app.ps1` | Search with scoring details (`-Json`, `-All`). | 0 found, 2 none, 1 error |
| `scripts/launch-app.ps1` | Resolve then launch. `-Variant`, `-Index N`, `-DryRun`, `-Wait`. | 0 started, 2 not found/ambiguous, 3 target missing, 1 error |
| `scripts/list-startup.ps1` | **Read-only** report of what starts at logon/boot. | 0 ok, 1 error |
| `scripts/_common.ps1` | Shared helpers. | — |

### Query conditions

`search-app.ps1` and `find-app.ps1` accept these, combined with AND:

| Parameter | Values / meaning |
|---|---|
| `-Query <text>` | Fuzzy name/target match; Chinese supported; aliases expand |
| `-Scope` | `app` (default), `env`, `all` |
| `-Variant` | `native`, `web` — **app vs its web/PWA version** |
| `-Kind` | `uwp`, `pkg`, `lnk`, `url`, `uri`, `exe`, `file` |
| `-Launch` | `aumid`, `lnk`, `exe`, `cmd`, `vbs`, `ps1`, `uri`, `shell` |
| `-Source` | `appsFolder`, `shortcut`, `appPaths`, `path` |
| `-Name <regex>` / `-Target <regex>` | Match that field only |
| `-Limit N`, `-Json`, `-NamesOnly`, `-ShowUrl` | Output shape |

Selection order when several rows describe the same app:
**has launch arguments → is a `.lnk` → native over web → richer source → shorter target.**
That ordering exists so a shortcut carrying `--disable-gpu` is never displaced by a bare
Store AppID of the same name.

## Launch arguments must survive

Some shortcuts carry **machine-specific launch arguments** that are not optional. On this
machine GitHub Desktop needs them because a virtual display crashes its GPU process:

```powershell
# "GitHub Desktop cn.lnk"
TargetPath : C:\Users\Anicomig\AppData\Local\GitHubDesktop\GitHubDesktop.exe
Arguments  : --in-process-gpu --disable-gpu --no-sandbox --disable-gpu-sandbox
```

Dropping those arguments makes the app crash on start. Three separate defects used to
cause exactly that, all now fixed and covered by tests:

| Defect | Symptom | Fix |
|---|---|---|
| `$Args` used as a parameter name | **Every** shortcut's arguments silently became empty (144/144 lnk rows) | Renamed to `$CmdArgs` — `$Args` is a PowerShell automatic variable, so a parameter with that name always evaluates to `$null` |
| Shortcut resolved to `launch=exe` | Launching the exe directly bypassed the `.lnk`, losing WindowStyle/icon/environment as well as its encoded arguments | `.lnk` entries are forced to `launch=lnk` and launched via their `link` path |
| Dedup preferred `appsFolder` over `shortcut` | A bare AppID overwrote the argument-carrying shortcut | An entry **with arguments always wins** the dedup; then `.lnk` beats a resolved exe/AppID |

Verified behaviour:

| Case | Result |
|---|---|
| `launch-app.ps1 -Target <lnk>` | `Start-Process <lnk>` → target received all 4 arguments |
| `launch-app.ps1 -Query "GitHub Desktop cn"` | selects the `.lnk`, `-DryRun` prints the arguments |
| Shortcut with no arguments (e.g. OneDragon-Launcher) | launches the `.lnk`; nothing lost, nothing invented |
| Entry carrying args vs a bare Store AppID of the same name | the args-bearing shortcut wins |

**Rules this skill guarantees:**
- `.lnk` entries always launch **through the `.lnk`**, never through the resolved exe.
- Arguments read from the shortcut are stored in `args` and shown by `-DryRun`.
- Selection prefers an entry that has arguments, then `.lnk`, then native over web.
- `-DryRun` always prints `args` when present — check it before launching anything whose
  behaviour depends on flags.

**Verify arguments reached the process** (no need to launch the real app):

```powershell
# -DryRun shows what will be passed
launch-app.ps1 -Query "GitHub Desktop cn" -DryRun
```

If a shortcut's arguments are missing from the index, rebuild — the index is only as
fresh as its last build.

## Startup items (read-only)

`list-startup.ps1` answers "what runs automatically at logon?" It **never modifies
anything** — no registry writes, no shortcut edits, no enable/disable.

```powershell
# everything except scheduled tasks (fast, ~280 ms)
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/list-startup.ps1

# only what is actually enabled / only what is disabled
... list-startup.ps1 -EnabledOnly
... list-startup.ps1 -DisabledOnly

# one source only
... list-startup.ps1 -Source run        # registry Run
... list-startup.ps1 -Source folder     # Startup folders
... list-startup.ps1 -Source runonce

# name/command regex filter, and JSON for further processing
... list-startup.ps1 -Filter 'Edge|Snipaste'
... list-startup.ps1 -Json

# include scheduled tasks with a logon/boot trigger (slower: ~1.2 s)
... list-startup.ps1 -IncludeTasks
```

Sources and what they cover:

| `source` | Where | Measured |
|---|---|---|
| `folder` | `%APPDATA%` and `%ALLUSERSPROFILE%` Start Menu\Programs\Startup | 33 ms, 6 items |
| `run` | `HKCU`/`HKLM` `...\CurrentVersion\Run` (+ `WOW6432Node`) | 49 ms, 10 items |
| `runonce` | `HKCU`/`HKLM` `...\CurrentVersion\RunOnce` | included above |
| `task` | Scheduled tasks with `LogonTrigger`/`BootTrigger` (opt-in) | 1206 ms, 58 items |

Each item reports `name`, `command`, `source`, `location`, `state`
(`ENABLED`/`DISABLED`/`UNKNOWN`), plus `args` for shortcut entries.

### Enable/disable state comes from StartupApproved

Task Manager's "Enabled/Disabled" column is not stored with the Run entry itself; it
lives in Explorer's `StartupApproved` keys as `REG_BINARY`, where **byte 0 bit 0 clear
means enabled**. The script reads that to annotate each item.

Two consequences worth knowing:

- **Stale records are ignored.** `StartupApproved` keeps entries for programs that no
  longer exist. On this machine 6 of the 13 Run-state records were stale
  (`Clash Verge`, `Steam`, `BongoCat`, …) and they are correctly **not** reported as
  startup items — only real Run entries are listed, then annotated.
- **`UNKNOWN` is honest.** An entry that exists but has never been toggled has no
  StartupApproved record and no implied state. The script says `UNKNOWN` rather than
  guessing "enabled".

### Startup folder vs the app index

The app index scans `Startup` as a *subdirectory* of `...\Programs`, so a Startup
shortcut appears there like any other app and its `dir` field points at the **parent**
`...\Programs` folder. That is why `search-app.ps1` cannot filter "startup only" —
use `list-startup.ps1` for that question. The two are complementary:

| Question | Use |
|---|---|
| "What launches when I log in?" | `list-startup.ps1` |
| "How do I start app X?" | `search-app.ps1` / `launch-app.ps1` |
| "Is this startup item enabled?" | `list-startup.ps1 -EnabledOnly` |

## Coverage matrix

This table mirrors the "几类对象的覆盖情况" from the source document, plus what this skill adds.

| Object type | How it is covered | Launch path |
|---|---|---|
| **Microsoft Store / UWP apps** | ✅ Core. `shell:AppsFolder` yields the AUMID; stored as `kind=uwp`. | `explorer.exe shell:AppsFolder\<AUMID>` — independent of version folder and path |
| **Apps installed only via Start Menu / Settings** | ✅ Any app visible in the Start Menu is in `shell:AppsFolder`. | AUMID, or its exe if classic |
| **"In Start Menu but no physical .lnk on disk"** | ✅ Exactly why AUMID is used — launching never touches a .lnk file. | AUMID |
| **MSIX-packaged / bare AppID entries** (`Chrome`, `abnerworks.Typora`) | ✅ `kind=pkg`, launched by AppID. | `shell:AppsFolder\<AppID>` |
| **Web apps / PWAs installed by Edge** | ✅ **Detected via Publisher OID; real URL extracted from manifest.** `variant=web`. | `shell:AppsFolder\<AUMID>` |
| **Native program that also has a web version** | ✅ Both indexed separately, `variant=native` vs `variant=web`. | `-Variant` selects |
| **Custom `.lnk` folders / desktop `.lnk`** | ✅ Scanned, resolved via `WScript.Shell`, and **launched through the `.lnk` so its arguments/WindowStyle survive**. | `Start-Process <lnk>` |
| **User `.url` shortcuts / protocol handlers** | ✅ `variant=web` with parsed `URL=`; `dmmgameplayer://` etc. as `kind=uri`. | `Start-Process <target>` |
| **`.exe`** | ✅ From `App Paths`, `PATH` (env scope), and `shell:AppsFolder`. | `Start-Process <exe> -WorkingDirectory <dir>` |
| **`.cmd` / `.bat` user scripts** | ✅ `launch=cmd`. | `cmd.exe /c "<path>"` |
| **`.vbs` user scripts** | ✅ `launch=vbs`. | `wscript.exe "<path>"` |
| **`.ps1` user scripts** | ✅ `launch=ps1`. | `powershell -NoProfile -ExecutionPolicy Bypass -File "<path>"` |
| **CLI tools on `PATH`** | ✅ `source=path` in the **env** index, system dirs excluded. | `Start-Process <exe>` |
| **Documents opened by association** (`.chm`, `.html`, `.txt`) | ⚠️ Indexed but launched by shell association, not app identity. | `Start-Process <file>` |
| **Startup items** (Startup folder, Run/RunOnce, logon tasks) | ✅ **Read-only** via `list-startup.ps1`, with enabled/disabled state. Not part of the launch index. | n/a (report only) |

The `%ALLUSERSPROFILE%` / `%ProgramData%` choice: this skill standardises on
**`%ALLUSERSPROFILE%`** for all-users paths, and prefers **`%APPDATA%`** over
`%USERPROFILE%\AppData\Roaming`, matching the source document's guidance. All paths use
environment variables — no hardcoded usernames. Group-policy preference variables
(`%DesktopDir%`, `%CommonStartMenuDir%`, …) are deliberately **not** used.

## Configuration (`config.json`)

```jsonc
{
  "dataDir": "%LOCALAPPDATA%\\windows-app-launcher",  // index + logs live here
  "slowThresholdMs": 1500,      // runs slower than this get a log line
  "cacheTtlMinutes": 30,        // index age before auto-refresh
  "defaultLimit": 10,
  "sources": { "appsFolder": true, "shortcuts": true, "appPaths": true, "env": true },

  "builtinShortcutDirs": [ /* 8 standard folders, %ENV% variables only */ ],

  // Annotated custom folders. A plain string also works; the object form adds
  // a label/note that is copied onto every indexed entry as dirLabel/dirNote,
  // so a search result can say which collection an app belongs to.
  "customShortcutDirs": [
    {
      "path": "F:\\Users\\Anicomig\\Games",
      "label": "games",
      "note": "游戏快捷方式：Steam / miHoYo / 我的世界 / 模拟器 等。"
    },
    {
      "path": "F:\\Users\\Anicomig\\Instructions",
      "label": "tools",
      "note": "自建工具与启动脚本：DshLauncher、WSL 关机、OneDragon 等。"
    }
  ],

  "excludeDirPatterns": ["\\\\WindowsApps\\\\", "\\\\node_modules\\\\"],
  "excludeNamePatterns": ["^Uninstall", "^卸载", "Readme$"],

  // env scope: drop system directories that are pure noise
  "envExcludeDirPatterns": [
    "\\\\Windows\\\\system32$", "\\\\Windows\\\\SysWOW64$",
    "\\\\Windows\\\\WinSxS\\\\", "\\\\Windows\\\\System32\\\\Wbem\\\\", ...
  ],
  "envIncludeDirs": ["\\\\System32\\\\OpenSSH"],   // allow-list wins over exclude

  "aliases": { "微信": ["wechat","wx"], "浏览器": ["chrome","edge","firefox"], ... }
}
```

**Adding a custom folder** — edit `customShortcutDirs` and rebuild:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>/scripts/build-index.ps1 -Scope app -Force
```

Adding a folder changes the index signature, so a normal run rebuilds automatically.

### Custom folders carry provenance

`customShortcutDirs` accepts either a plain string or an annotated object:

```jsonc
"F:\\MyLaunchers"                                                   // plain
{ "path": "F:\\Games", "label": "games", "note": "游戏快捷方式" }    // annotated
```

Annotated folders stamp every entry they contribute with `dir`, `dirLabel`,
`dirNote`, `customDir`. That is how a result can be attributed to a collection
instead of showing a bare path — useful when two folders hold shortcuts for the
same app.

Current annotations on this machine:

| Path | Label | Meaning |
|---|---|---|
| `F:\Users\Anicomig\Games` | `games` | 游戏快捷方式：Steam / miHoYo / 我的世界 / 模拟器 |
| `F:\Users\Anicomig\Instructions` | `tools` | 自建工具与启动脚本：DshLauncher / WSL 关机 / OneDragon |

### Duplicates across folders are expected — priority decides

A shortcut often exists both in a custom folder and in the Start Menu. Only one
row survives per `name + target + variant`, chosen by this strict order:

| Priority | Rule | Why |
|---|---|---|
| 1 | **has launch arguments** | A shortcut with `--disable-gpu` encodes a machine-specific fix; a bare AppID does not. |
| 2 | **`launch = lnk`** | Preserves the shortcut's WindowStyle, icon, environment, and encoded arguments. |
| 3 | native over `web` | A plain "open X" should not silently start the PWA. |
| 4 | richer source (`appsFolder` > `shortcut` > `appPaths` > `path`) | Prefer a real registered app over a stray exe on `PATH`. |
| 5 | shorter target | Deterministic tie-break. |

So it is normal that a custom folder holds 11 shortcuts while the index shows
fewer rows — the Start-Menu copy of the same app won on an earlier tie-break.
**No arguments are ever lost by this collapse** (verified: all 47 argument-bearing
shortcuts on disk are present in the index).

If you need the custom-folder copy specifically, target its `.lnk` directly:

```powershell
launch-app.ps1 -Target "F:\Users\Anicomig\Games\Black Myth Wukong.lnk"
```

**Tuning the env scope.** If `-Scope env` is too noisy, add a directory to
`envExcludeDirPatterns`. If a useful system tool got dropped, add its directory to
`envIncludeDirs` — the allow-list is checked first.

## Index format

One compact JSON object per line — chosen over pretty JSON (363 KB / 95k tokens) and
Markdown (115 KB / 30k tokens) because it is both the smallest parseable form and
line-filterable without full deserialization:

```json
{"name":"微信","kind":"file","launch":"exe","target":"D:\\...\\Weixin.exe","args":"","workDir":"","source":"appsFolder","variant":"native"}
{"name":"抖音","kind":"uwp","launch":"aumid","target":"www.douyin.com-6B43A9D7_pt8tva5bcys20!App","args":"","workDir":"","source":"appsFolder","variant":"web","webUrl":"https://www.douyin.com/","webHost":"www.douyin.com","aumid":"www.douyin.com-6B43A9D7_pt8tva5bcys20!App"}
```

Fields: `name`, `kind` (`uwp|pkg|file|lnk|url|uri|exe`), `launch`
(`aumid|uri|lnk|exe|cmd|vbs|ps1|shell`), `target`, `args`, `workDir`, `source`
(`appsFolder|shortcut|appPaths|path`), `variant` (`native|web`), optional `webUrl`,
`webHost`, `aumid`, `link`, and for shortcut-folder entries `dir`, `dirLabel`,
`dirNote`, `customDir`.

`launch` decides how the app is started — always dispatch on it, never guess from the
file extension. `variant` decides *which* app the user meant.

## Logging (`logs/slow-runs.jsonl`)

Per the "output to a file only when it takes longer than 1.5 s" requirement, **nothing is
logged for fast runs**. A line is appended only when a run is slow:

```json
{"ts":"2026-10-31T22:36:43.7+08:00","action":"build","scope":"all","ms":1352,"app":446,"env":237,"slow":false}
```

After the env-scope exclusions the build now lands around 1.35 s, so most builds stay
silent. Inspect with:

```powershell
Get-Content "$env:LOCALAPPDATA\windows-app-launcher\logs\slow-runs.jsonl" -Tail 20
```

## Behaviour you should rely on

- **AUMID is the launch path for Store and PWA apps.** Never try to locate a Store app's
  `WindowsApps\...` folder — it changes on every update.
- **Native beats web by default.** `launch-app.ps1` picks the real program; pass
  `-Variant web` for the PWA. Search shows both, tagged.
- **`-DryRun` before launching anything unfamiliar.** It prints the exact target,
  args, and working directory without starting a process.
- **Ambiguity is surfaced, not guessed.** If two *different* app names score equally
  (`记事本` UWP vs `notepad` Win32), `launch-app.ps1` exits 2 and lists candidates with
  their `[app]`/`[web]` tag; re-run with `-Index N` or `-Variant`.
- **Missing targets fail loudly** with exit code 3 rather than silently doing nothing.
- **Exit codes, not output text, are the contract.**

## Common mistakes

| Mistake | Correct approach |
|---|---|
| **Naming a parameter `$Args`** | `$Args` is a PowerShell automatic variable; a parameter of that name is always `$null`. Use `$CmdArgs`. This silently emptied **every** shortcut's arguments once. |
| Resolving a `.lnk` and launching its target exe | Launch the `.lnk` itself — the target exe knows nothing about the shortcut's arguments, WindowStyle or environment. |
| Letting a bare AppID replace a shortcut with arguments | Dedup must rank "has arguments" above source priority, or machine-specific fixes like `--disable-gpu` vanish. |
| Treating `D:\Program Files\x.exe` as a URI | A drive path also matches `^[a-z]+:`. Check for `X:\` **before** testing for a URI scheme. |
| Launching a Store or PWA app by its exe path | Use `shell:AppsFolder\<AUMID>`. |
| Assuming a hostname-looking AUMID means "web" | `www.douyin.com-6B43A9D7_...!App` needs Publisher-OID confirmation; use the `variant` field, don't re-derive it. |
| Dropping `variant` from JSON output | Consumers rank on it. `find-app.ps1 -Json` must emit it or launch defaults silently flip to the web version. |
| Indexing all of `%PATH%` into the app index | Keep CLI tools in `-Scope env`; system dirs are excluded by config. |
| Parsing the index with `ConvertFrom-Json` on every line | Prefilter raw lines with `.Contains()`, then parse only candidates (400 ms → ~1 ms). |
| Reading the whole index into the agent's context | Run `search-app.ps1`; only hits reach the context. |
| Hardcoding `C:\Users\<name>\...` | Use `%USERPROFILE%` / `%APPDATA%` / `%PUBLIC%` / `%ALLUSERSPROFILE%`. |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `no match for: X` but the app exists | Rebuild: `build-index.ps1 -Scope app -Force`. |
| A CLI tool is missing | It lives in the env scope: `search-app.ps1 -Query X -Scope env`, and build with `-Scope env`. |
| A useful system tool disappeared from env | Add its directory to `envIncludeDirs` (allow-list beats exclusions). |
| Search finds it, launch says `target missing on disk` | The shortcut points at a moved/deleted file. Rebuild; if it persists, the app was uninstalled. |
| Build is slow every time | Set `sources.env` to `false`, or raise `cacheTtlMinutes`. |
| Two entries with the same name | That is intentional when one is `variant=web`. Use `-Variant` to pick. |
