---
name: vault-sync
description: 同步 ObsidianNoteLibrary 笔记库与 GitHub 私有远程。用于查看同步状态、对比本地与远程差异、安全拉取远程更新、提交并推送本地改动。当用户说「同步笔记库」「拉取远程更新」「推送笔记」「看看有没有新提交」「本地和远程差多少」「三端同步」时使用。优先使用 gh CLI 获取远程信息，git 负责本地操作。
---

# 笔记库同步（vault-sync）

同步这个 Obsidian 笔记库（`Anicomig/ObsidianNoteLibrary`，私有）与 GitHub 远程。
三端共用同一个仓库：Windows PC（SZH2467）、Redmi K80 手机、小米平板 7。

> [!warning] 只在需要同步时用
> 用户没提同步、拉取、推送、对比远程时，不要主动调用本技能。
> 用户明确说「不要改动」「只拉取」时，只跑 `sync-pull.py`，绝不执行 `sync-push.py`。

## 核心原则

1. **gh 优先** —— 远程侧信息（最新提交、compare、仓库体积、登录状态）走 `gh` API，比 `git fetch` 轻，且不依赖本地 fetch 状态。gh 不可用时脚本自动降级到 git。
2. **破坏性操作默认预演** —— `sync-pull.py` / `sync-push.py` 不加 `--apply` 只报告不执行。
3. **绝不制造分叉** —— 落后远程时拒绝推送；有未推送提交时拒绝拉取。冲突留给人工处理。
4. **中文路径** —— 所有 git 调用带 `-c core.quotepath=false`，否则中文文件名会变成八进制转义（`\351\242\206` 这种）。

## 三个脚本

全部在 `scripts/` 下，用 Python 3 运行（脚本内部调 `gh` 和 `git`；不用 PowerShell 是为了避开引号转义问题）。

| 脚本 | 用途 | 是否改动仓库 |
|---|---|---|
| `sync-status.py` | 同步状态报告 | 只读 |
| `sync-pull.py` | 安全拉取 | 仅在 `--apply` 时 |
| `sync-push.py` | 提交并推送 | 仅在 `--apply` 时 |

## 快速开始

### 查看状态

```bash
python scripts/sync-status.py
```

输出仓库路径、分支、HEAD、远程 HEAD、领先/落后数量、未推送提交、工作区改动，最后给一句结论与建议。

退出码：`0` 已同步 / `1` 有分歧需处理 / `2` 环境错误。

### 拉取远程更新

```bash
python scripts/sync-pull.py                          # 预演：列出会拉下什么、哪些文件会变
python scripts/sync-pull.py --apply                  # 真正拉取（--ff-only）
python scripts/sync-pull.py --apply --stash          # 工作区脏时先 stash，拉完尝试恢复
python scripts/sync-pull.py --apply --timeout 600    # 手机端网络慢时加大超时
```

预演会输出：将要拉取的提交列表 + `git diff --name-status` 的**具体变更文件**（A/M/D）。

### 推送本地改动

```bash
python scripts/sync-push.py                                       # 预演：看会提交什么
python scripts/sync-push.py --apply -m "docs: 更新笔记"            # 提交并推送
```

推送前会先 `fetch` 检查是否落后远程，落后则**拒绝推送**并提示先 pull。
推送后用 `gh` 复核远程 HEAD 是否已指向本地提交。

## 典型工作流

### 日常：拉取 → 改 → 推送

```bash
python scripts/sync-status.py            # 1. 看状态
python scripts/sync-pull.py --apply      # 2. 有更新就拉
# ... 编辑笔记 ...
python scripts/sync-push.py --apply -m "docs: 补充 XXX 笔记"    # 3. 推送
```

### 用户说「只拉取，不要改动推送」

```bash
python scripts/sync-pull.py --apply
```

到此为止。**不要**跑 `sync-push.py`，不要 `git add` / `git commit`。

### 三端冲突（已分叉）

`sync-status.py` 报 `diverged` 时，说明本地和远程各有新提交：

```bash
git -c core.quotepath=false log --oneline origin/main..HEAD   # 本地独有的
git -c core.quotepath=false log --oneline HEAD..origin/main   # 远程独有的
```

两种处理方式，让用户选：

- **保留两边** —— `git pull --rebase`，逐个解决冲突
- **丢弃本地** —— `git reset --hard origin/main`（危险，先确认本地改动已备份）

> [!danger] 不要自动 rebase
> 冲突解决涉及内容判断，必须让用户确认。脚本遇到 `diverged` 只会报错退出。

## gh 的用法

脚本内部用到的 gh 命令（想手动查时可直接用）：

```bash
# 登录状态与权限
gh auth status

# 仓库概况（私有性、默认分支、体积、最后推送时间）
gh repo view --json name,owner,isPrivate,defaultBranchRef,diskUsage,pushedAt,url

# 远程最新提交（jq 表达式里的分隔符是真正的 TAB 字符）
gh api "repos/Anicomig/ObsidianNoteLibrary/commits?per_page=1" --jq '.[0].sha'

# 对比两个 ref（ahead/behind）
gh api "repos/Anicomig/ObsidianNoteLibrary/compare/<base>...<head>" --jq '{status:.status, ahead:.ahead_by, behind:.behind_by}'
```

> [!tip] PowerShell 里 --jq 的引号会被吞
> 在 PowerShell 直接敲带引号的 `--jq` 表达式容易报 `accepts 1 arg(s), received 2`。
> 用 Python 脚本调用，或把表达式写进变量再传，或改用 `--template`。

## 参数与环境

三个脚本共用的参数：

| 参数 | 说明 |
|---|---|
| `--vault <路径>` | 仓库路径。省略时依次尝试：环境变量 `VAULT_DIR` → 从当前目录向上找 `.git` |
| `--no-gh` | 不调用 gh，纯用 git |
| `--timeout <秒>` | 网络操作超时（pull/push 脚本），默认 300 |

## 三端适配

本技能要在三个不同环境里跑通，脚本已内置平台探测，**无需手工指定平台**。

| 项 | SZH2467（Windows） | Redmi K80 / 小米平板 7（Android proot） |
|---|---|---|
| 仓库路径 | `F:/Users/Anicomig/Documents/ObsidianNoteLibrary` | `/sdcard/Documents/ObsidianNoteLibrary` |
| 路径分隔符 | 反斜杠 | 正斜杠 |
| git | 2.54.0 | 2.43.0 |
| gh | 2.102.0 | 2.45.0 |
| python | 3.14.4 | 3.12.15 |
| 凭据 | Git Credential Manager | `/root/.git-credentials` |
| 默认超时 | 300 秒 | **600 秒**（移动网络慢） |
| 沙箱 | 正常 | 无后端，需 `danger-full-access` |

适配方式：

- **平台探测** —— `sync_platform.py` 用 `sys.platform` + `/sdcard` 存在性判定，不靠用户声明
- **路径归一化** —— `norm()` 统一转 POSIX 风格，反斜杠→正斜杠、折叠重复斜杠（保留 UNC 的 `//` 开头）
- **仓库自动定位** —— 按平台给候选路径（Windows 试 `F:`/`C:`，移动端试 `/sdcard/Documents/`），再回落到向上找 `.git`
- **超时自动分档** —— Windows 300 秒，移动端 600 秒
- **gh 最小子集** —— 只用三端都支持的 `auth status` / `repo view --json` / `api --jq`

查本机平台：

```bash
python scripts/sync-status.py --platform
```

> [!note] 三端实测细节
> 完整对照表、各端注意事项与验证步骤见 `references/platform-adaptation.md`。

## 相关文件

- `scripts/sync_platform.py` —— 三端平台探测与路径归一化
- `scripts/sync_common.py` —— 共用模块（仓库定位、gh/git 封装、状态判定）
- `references/platform-adaptation.md` —— 三端环境对照与适配策略
- `references/troubleshooting.md` —— 常见问题与错误处理

## 边界

- 只管**同步**，不管笔记内容。笔记的格式规范见 `obsidian-markdown` 技能。
- 不改 `.gitignore`、不改远程配置、不处理凭据录入（登录失败让用户手动 `gh auth login`）。
- `_scripts/` 目录被 `.gitignore` 排除，**不会**被推送，同步时不用管它。
- `.agents/` 本身**会随仓库同步**（三端共用同一套技能），但被 Obsidian 的 `userIgnoreFilters` 排除索引。
