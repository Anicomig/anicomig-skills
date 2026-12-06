# 三端环境适配

本技能要在三个完全不同的环境里跑通。本文记录实测差异与对应的适配策略。

## 一、三端实测对照

| 项 | SZH2467（Windows） | SzhRedMiK80（手机） | SzhMiPad7（平板） |
|---|---|---|---|
| 系统 | Windows 11 专业版 26200 | Android 16 · proot Ubuntu 24.04.5 | Android 16 · proot Ubuntu 24.04.5 |
| 架构 | x86_64 | arm64-v8a | arm64-v8a |
| 仓库路径 | `F:/Users/Anicomig/Documents/ObsidianNoteLibrary` | `/sdcard/Documents/ObsidianNoteLibrary` | `/sdcard/Documents/ObsidianNoteLibrary` |
| 路径分隔符 | 反斜杠 | 正斜杠 | 正斜杠 |
| git | 2.54.0.windows.1 | 2.43.0 | 2.43.0 |
| gh | 2.102.0 | 2.45.0 | 2.45.0 |
| python | 3.14.4 | 3.12.15 | 3.12.15 |
| 凭据 | Git Credential Manager | `/root/.git-credentials` | `/root/.git-credentials` |
| 沙箱 | 正常 | 无后端，需 `danger-full-access` | 无后端，需 `danger-full-access` |
| 网络 | 一般 | 移动网络，fetch 慢 | 移动网络，fetch 慢 |
| `zip` | 有（`tar -a`） | 有 | 有（2026-11-13 补装） |
| `7z` | 未核实 | 7-Zip 23.01 | 7-Zip 23.01 |
| `zstd` | 未核实 | 1.5.5 | 未装 |

## 二、适配策略

### 1. 平台探测（`sync_platform.py`）

不靠用户声明，运行时自动判定：

```python
IS_WINDOWS = sys.platform.startswith("win")
IS_ANDROID_PROOT = (not IS_WINDOWS) and (
    os.path.isdir("/sdcard")
    or "ANDROID_ROOT" in os.environ
    or os.path.exists("/system/build.prop")
)
```

用「`/sdcard` 是否存在」判定 Android，比读 `uname` 可靠 —— proot 里 `uname` 报的是内核版本，看不出是 Android。

查本机平台：

```bash
python scripts/sync-status.py --platform
```

输出平台名、git/gh 版本、默认超时、候选仓库路径。

### 2. 路径归一化

三端路径分隔符不同。所有路径经 `norm()` 转成 POSIX 风格：

| 输入 | 输出 |
|---|---|
| `F:\Users\...\ObsidianNoteLibrary\` | `F:/Users/.../ObsidianNoteLibrary` |
| `/sdcard//Documents//x` | `/sdcard/Documents/x` |

git 接受正斜杠路径，所以归一化后传给 git 没有问题。

> [!warning] 不能简单折叠 `//`
> UNC 路径（`//server/share`）开头就是双斜杠。`norm()` 对 `//` 开头单独处理。

### 3. 仓库自动定位

`find_vault()` 的候选顺序：

1. `--vault` 显式参数
2. 环境变量 `VAULT_DIR`
3. 按平台的内置候选路径（Windows 试 `F:`、`C:`；移动端试 `/sdcard/Documents/`）
4. 从当前目录向上找 `.git`

所以在任何一端，只要 `cd` 进仓库直接跑脚本就能用，不用带路径。

### 4. 超时按平台给默认值

| 平台 | 默认 `--timeout` |
|---|---|
| Windows | 300 秒 |
| Android proot | 600 秒 |

移动端网络慢，fetch 经常超过 5 分钟。要再加大：

```bash
python scripts/sync-pull.py --apply --timeout 900
```

### 5. gh 版本差异

三端 gh 版本差很大（2.45 vs 2.102），只使用**三端都支持的最小子集**：

| 命令 | 2.45 | 2.102 | 用不用 |
|---|---|---|---|
| `gh auth status` | 有 | 有 | 用 |
| `gh repo view --json` | 有 | 有 | 用 |
| `gh api <path> --jq` | 有 | 有 | 用 |
| `gh api --paginate` | 有 | 有 | 不用（本库提交量不需要） |
| `gh pr` / `gh issue` | 有 | 有 | 不用（本库不用 PR 流） |

gh 不可用时自动降级到 git（`--no-gh` 可强制）。

## 三、各端注意事项

### Windows（SZH2467）

- 终端默认 GBK，中文输出乱码 —— 先 `chcp 65001`
- `core.quotepath` 默认 true，中文文件名会变成八进制 —— 脚本已统一加 `-c core.quotepath=false`
- 仓库在 `F:`，Java学习目录是指向 `G:` 的 JUNCTION（被 gitignore，不参与同步）

### 手机 / 平板（proot）

- 没有沙箱后端，执行命令需要 `danger-full-access`
- 凭据在 `/root/.git-credentials`（600），**不要**写进 `.git/config` 的 remote URL —— `.git/` 在共享存储上会被同步
- 平板已于 2026-11-13 补装 `zip 3.0` 与 7-Zip 23.01，备份脚本在平板上不再因缺 `zip` 失败（本技能不做备份，不受影响）
- `/sdcard` 是 Android 共享存储，容器内也可从 `/root/手机存储` 访问

## 四、验证方式

在三端分别跑：

```bash
python .agents/skills/vault-sync/scripts/sync-status.py --platform
```

应分别输出 `platform: windows` / `platform: android-proot`，且 `candidate_vaults` 里第一项是本机真实路径。

再跑一次只读状态：

```bash
python .agents/skills/vault-sync/scripts/sync-status.py
```

三端都应能正确报出分支、HEAD、领先/落后、工作区状态。
