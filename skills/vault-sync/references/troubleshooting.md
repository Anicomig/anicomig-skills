# 同步故障排查

## 一、脚本自身的问题

### 报「找不到 git 仓库」

```
错误: 找不到 git 仓库。用 --vault 指定，或设置 VAULT_DIR。
```

脚本定位仓库的顺序：`--vault` → 环境变量 `VAULT_DIR` → 从当前目录向上找 `.git`。

在库里直接跑没问题；从别处调用时显式给路径：

```bash
python scripts/sync-status.py --vault "F:/Users/Anicomig/Documents/ObsidianNoteLibrary"
```

### 中文文件名变成 \351\242\206

这是 Git 的 `core.quotepath` 默认行为。本技能所有 git 调用都带了 `-c core.quotepath=false`，
所以脚本输出正常。但**你自己手敲 git 命令**时仍会遇到，加上即可：

```bash
git -c core.quotepath=false status
```

### 输出乱码（Windows 终端）

Windows 的 PowerShell 默认 GBK，Python 输出 UTF-8 中文会乱码。执行前：

```powershell
chcp 65001
```

或把结果重定向到文件再用 UTF-8 读取。**脚本文件本身是 UTF-8，内容没问题。**

### gh 报 accepts 1 arg(s), received 2

PowerShell 把 `--jq` 后面的表达式按空格拆成了多个参数。三种解法：

1. 用本技能的 Python 脚本（推荐，内部用 subprocess 传数组，不经过 shell）
2. 把表达式存进变量：`$q = '.[0].sha'; gh api ... --jq $q`
3. 改用 `--template`

## 二、同步状态异常

### diverged（已分叉）

本地和远程各有新提交。**不要直接 push，也不要无脑 pull。**

```bash
git -c core.quotepath=false log --oneline origin/main..HEAD   # 本地独有
git -c core.quotepath=false log --oneline HEAD..origin/main   # 远程独有
```

- 想保留两边：`git pull --rebase`，逐个解冲突
- 想丢弃本地：`git reset --hard origin/main`（**先确认本地改动有备份**）

### 一直显示「落后 N 个提交」但拉不下来

先确认 remote ref 是不是旧的：

```bash
git fetch origin --prune
git -c core.quotepath=false status -sb
```

如果是网络问题，`sync-pull.py` 的 fetch 会报超时，加大 `--timeout`：

```bash
python scripts/sync-pull.py --apply --timeout 600
```

### 工作区脏但不知道改了什么

```bash
git -c core.quotepath=false status --porcelain
git -c core.quotepath=false diff          # 已跟踪文件的改动
git -c core.quotepath=false diff --stat   # 只看概览
```

## 三、凭据与认证

### Windows PC：Git Credential Manager

`git push` 走 Windows 登录态，一般无需干预。凭据异常时：

```powershell
git credential-manager diagnose
```

### 手机 / 平板：/root/.git-credentials

凭据是明文存的文件。查看（注意别外泄）：

```bash
ls -l /root/.git-credentials
git config --global credential.helper store
```

Token 过期时 push 会报 401。重新生成 PAT 后写回该文件，格式：

```
https://<用户名>:<PAT>@github.com
```

### gh 未登录

```bash
gh auth status      # 看当前状态
gh auth login       # 重新登录（需要用户交互，不要让脚本自动做）
```

> [!warning] 不要让脚本代替用户登录
> `gh auth login` 需要浏览器或粘贴 token，属于凭据录入。脚本只检测、不录入。

## 四、三端特有情况

### Java学习 目录是 JUNCTION（仅 Windows）

`30-资源/Java学习/` 指向 `G:\ObsidianLibrary\...`，且被 `.gitignore` 排除。
同步时**不参与**，不要试图让它入库。

### _scripts/ 目录不入库

`.gitignore` 里排除了 `_scripts/`，那是本机脚本区。同步时不用管它，
`git status` 看不到它是**正常的**。

### .agents/ 目录不入库

技能本身在 `.gitignore` 里（第 7 行），所以：
- 手机上**没有**这个 vault-sync 技能，除非手动拷过去
- 改技能不会随 push 同步到其他端

## 五、安全检查清单

推送前确认：

- [ ] `sync-status.py` 显示 `behind 0`
- [ ] 工作区改动都是自己想提交的
- [ ] 没有把 `.env`、token、私密路径写进笔记
- [ ] 提交信息能说清改了什么

拉取前确认：

- [ ] 工作区干净，或已明确要 `--stash`
- [ ] 预演里列出的变更文件没有自己正在改的（否则 stash pop 会冲突）
