# aria2 exit codes and RPC error surface

## Exit codes

Source: `src/error_code.h` (aria2 1.37.0). All 33 values.

| Code | Identifier | Meaning | Retry |
|---|---|---|---|
| 0 | FINISHED | success | — |
| 1 | UNKNOWN_ERROR | unknown error | maybe |
| 2 | TIME_OUT | timeout | ✅ |
| 3 | RESOURCE_NOT_FOUND | resource not found (404) | ❌ |
| 4 | MAX_FILE_NOT_FOUND | `--max-file-not-found` exceeded | ❌ |
| 5 | TOO_SLOW_DOWNLOAD_SPEED | below `--lowest-speed-limit` | ✅ |
| 6 | NETWORK_PROBLEM | network problem | ✅ |
| 7 | IN_PROGRESS | still downloading (RPC state only) | — |
| 8 | CANNOT_RESUME | cannot resume | ✅ from scratch |
| 9 | NOT_ENOUGH_DISK_SPACE | not enough disk space | ❌ |
| 10 | PIECE_LENGTH_CHANGED | piece length changed | ❌ |
| 11 | DUPLICATE_DOWNLOAD | same file already downloading | ❌ |
| 12 | DUPLICATE_INFO_HASH | duplicate info hash | ❌ |
| 13 | FILE_ALREADY_EXISTS | file exists (`--auto-file-renaming=false`) | ❌ |
| 14 | FILE_RENAMING_FAILED | rename failed | ❌ |
| 15 | FILE_OPEN_ERROR | cannot open the file | ❌ |
| 16 | FILE_CREATE_ERROR | cannot create the file | ❌ |
| 17 | FILE_IO_ERROR | file I/O error | maybe |
| 18 | DIR_CREATE_ERROR | cannot create the directory | ❌ |
| 19 | NAME_RESOLVE_ERROR | DNS resolution failed | ✅ |
| 20 | METALINK_PARSE_ERROR | Metalink parse failed | ❌ |
| 21 | FTP_PROTOCOL_ERROR | FTP protocol error | maybe |
| 22 | HTTP_PROTOCOL_ERROR | HTTP protocol error | maybe |
| 23 | HTTP_TOO_MANY_REDIRECTS | too many redirects | ❌ |
| 24 | HTTP_AUTH_FAILED | HTTP auth failed | ❌ |
| 25 | BENCODE_PARSE_ERROR | bencode parse failed | ❌ |
| 26 | BITTORRENT_PARSE_ERROR | torrent parse failed | ❌ |
| 27 | MAGNET_PARSE_ERROR | magnet parse failed | ❌ |
| 28 | OPTION_ERROR | bad option value | ❌ |
| 29 | HTTP_SERVICE_UNAVAILABLE | 503 service unavailable | ✅ |
| 30 | JSON_PARSE_ERROR | JSON parse failed | ❌ |
| 31 | REMOVED | task was removed | ❌ |
| 32 | CHECKSUM_ERROR | checksum mismatch (file kept) | ❌ |

### Codes that surprise people

- **1 for an unreachable proxy.** A dead `--all-proxy` target yields
  `Network problem has occurred` with **exit 1**, not 6. Measured.
- **3 for a 404 in `--dry-run` mode too**, so `check` is a valid preflight.
- **28 for `-x 32`**, with the message naming the offending option. The real
  limit is 1–16.
- **32 keeps the file on the raw path.** Verified: a 15.8 MB download with a
  wrong digest left the full file on disk. The wrapper deletes it and reports
  `checksum mismatch; file removed`; a 40-byte `.aria2` stub may remain, which
  is harmless and does not poison a later run.
- **13 needs two conditions.** A complete file is *not* enough: with
  `--continue=true` aria2 reports it as already-finished (exit 0). Exit 13 only
  appears with `--continue=false` **and** `--auto-file-renaming=false` when the
  target exists. Measured on all four combinations.

### Wrapper-specific codes

The script raises codes above aria2's 0–32 range so they cannot collide:

| Code | Meaning | Raised before downloading? |
|---|---|---|
| 64 | unusable digest (empty, not 64 hex chars, or a placeholder) | ✅ yes |
| 69 | `aria2c` not found, or the given path is not runnable | ✅ yes |
| 70 | daemon not running / not reachable | ✅ yes |
| 71 | file to verify does not exist | ✅ yes |

An explicit `--aria2c` / `ARIA2C_BIN` that points at a missing file is **69**,
never a silent fallback to PATH. A file that exists but cannot be executed
(wrong architecture, not a binary) is also **69**, not a Python traceback.

### Raw names for the wrapper's conveniences

These four wrapper flags have no raw equivalent under the same name; raw aria2c
rejects all of them with exit 28:

| Wrapper | Raw aria2c |
|---|---|
| `--sha256 <hex>` | `--checksum=sha-256=<hex> --check-integrity=true` |
| `--limit 2M` | `--max-download-limit=2M` |
| `--no-rename` | `--auto-file-renaming=false --continue=false` |
| `--force` | (keep `--continue=true`) |

## Option ranges (from `src/OptionHandlerFactory.cc`)

| Option | Default | Range |
|---|---|---|
| `--min-split-size` | `20M` | 1M – 1G |
| `--max-connection-per-server` | `1` | **1 – 16** |
| `--split` | `5` | 1 – unlimited |
| `--summary-interval` | `60` | 0 – INT32_MAX |
| `--file-allocation` | `prealloc` | none/prealloc/trunc/falloc |

`--max-connection-per-server` is the only one with a hard ceiling of 16.

## JSON-RPC surface

Endpoint: `POST http://127.0.0.1:<port>/jsonrpc`, also available over
WebSocket at `ws://127.0.0.1:<port>/jsonrpc` and over HTTP GET.

Auth: prepend `"token:<secret>"` as the **first element of `params`**.

36 methods (`system.listMethods`): `addUri`, `addTorrent`, `addMetalink`,
`remove`, `forceRemove`, `pause`, `pauseAll`, `forcePause`, `forcePauseAll`,
`unpause`, `unpauseAll`, `tellStatus`, `getUris`, `getFiles`, `getPeers`,
`getServers`, `tellActive`, `tellWaiting`, `tellStopped`, `changePosition`,
`changeUri`, `getOption`, `changeOption`, `getGlobalOption`,
`changeGlobalOption`, `getGlobalStat`, `purgeDownloadResult`,
`removeDownloadResult`, `getVersion`, `getSessionInfo`, `shutdown`,
`forceShutdown`, `saveSession`, `system.multicall`, `system.listMethods`,
`system.listNotifications`.

### Three signature traps

**`tellActive` takes no positional arguments.**

```
tellActive(token, 0, 1000) → {"error":{"code":1,"message":"The parameter at 0 has wrong type."}}
```

`tellWaiting(token, offset, num)` and `tellStopped(token, offset, num)` do take
them. A wrapper that loops over all three with the same argument list will
silently drop every active task.

**`tellStatus` default fields do not include `remainingTime`.**

```
bitfield, completedLength, connections, dir, downloadSpeed, files,
gid, numPieces, pieceLength, status, totalLength, uploadLength, uploadSpeed
```

Compute ETA as `(totalLength - completedLength) / downloadSpeed`.

**`system.multicall` puts the token inside every sub-call, not outside.**

```jsonc
// ❌ "The parameter at 0 has wrong type."
{"method":"system.multicall","params":["token:t",[{...}]]}

// ✅ [["gid1"],["gid2"],["gid3"]]
{"method":"system.multicall","params":[[
  {"methodName":"aria2.addUri","params":["token:t",["<url>"],{...}]},
  {"methodName":"aria2.addUri","params":["token:t",["<url>"],{...}]}
]]}
```

### Notifications (WebSocket only)

```
system.listNotifications →
  aria2.onDownloadStart, aria2.onDownloadPause, aria2.onDownloadStop,
  aria2.onDownloadComplete, aria2.onDownloadError, aria2.onBtDownloadComplete
```

Measured: subscribing over WebSocket and starting a download produced
`{"method":"aria2.onDownloadStart","params":[{"gid":"…"}]}` within 2 seconds.
Use push instead of polling for long downloads.

## Session persistence

For cross-process resume:

```
--save-session=<file> --save-session-interval=1 --input-file=<file>
```

- `--input-file` **must point at an existing file** or aria2 exits 1 with
  `Failed to open the file … cause: File not found`. Create an empty one first.
- The interval is the whole crash-recovery window: a process killed inside the
  interval loses everything. Measured: interval 30 lost a task killed at 4 s;
  interval 1 recovered it with the same GID and resumed from the same byte.
- Restored tasks come back as `paused` when the session recorded `pause=true`,
  otherwise they resume immediately.
- `--input-file` + `--save-session` on a running daemon gives you "queue
  survives reboot" with no extra code.
