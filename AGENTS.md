# AGENTS.md

> 本文件由 DSH 的 `dsh-agent-instructions` 插件自动发现并注入新会话的系统提示词。
> 项目根由 `.git` 标记确定；候选文件名为 `AGENTS.md` / `CLAUDE.md`。
> **新会话开始时先读本文件，再读 `README.md`。**

---

## 这是什么

一个**个人技能仓库**，通过 [@michengai/dsh-skills-manager](https://github.com/MichengAI/dsh-skills-manager) 插件的「发现 → 添加仓库」对外分发 Agent 技能。

- 远端：https://github.com/Anicomig/anicomig-skills （**公开仓库**）
- 订阅方式：插件「添加仓库」→ 填 `anicomig/anicomig-skills` → 技能子目录填 `skills`
- 当前技能数：**33**（`~/.dsh/skills` 22 + `~/.agents/skills` 5 + Obsidian 6）

## 核心机制：技能实体不在本仓库

这是本项目**最容易搞错的一点**，先读懂再动手。

```
F:\Users\Anicomig\.dsh\skills\everything-cli          ← 实体文件真正所在
                            ↑ junction
F:\Users\Anicomig\Documents\workspace\anicomig-skills\
  skills\everything-cli                                ← 本仓库只持有链接
```

| 事实 | 含义 |
|---|---|
| `skills/` 下 33 个目录**全是 Windows junction** | 实体文件在三个来源目录，改那边这边立即可见 |
| git 把 junction **当作普通目录展开** | 索引里是正常的 `100644` 文件，**内容会真的进仓库** |
| git 索引**没有** `120000` 模式 | 订阅者克隆后拿到的是**普通目录**，不是链接 —— 这是正确行为 |
| `roots/` 下 3 个根 junction **被 gitignore** | 纯本机视图，不入库 |
| junction **不随 clone 传播** | 换机器或重新 clone 后必须跑 `setup-links.ps1` 重建 |

### 三个来源根

| 键 | 路径 | 技能数 |
|---|---|---|
| `dsh` | `F:\Users\Anicomig\.dsh\skills` | 22 |
| `agents` | `C:\Users\Anicomig\.agents\skills` | 19（其中 5 个进仓库） |
| `obsidian` | `F:\Users\Anicomig\Documents\ObsidianNoteLibrary\.agents\skills` | 7（其中 6 个进仓库） |

**重名处理规则**：`~/.dsh/skills` > `~/.agents/skills` > Obsidian。14 个同名技能取 `.dsh` 那份。

⚠️ `C:\Users\Anicomig\.dsh` 是指向 `F:\Users\Anicomig\.dsh` 的 junction。**多层 junction 实测 git 能正常展开**，但用 `es.exe` 搜 `C:\Users\Anicomig\.dsh\skills` 会返回 0 —— Everything 只索引真实路径。

## 目录结构

| 路径 | 说明 | 入库 |
|---|---|---|
| `skills/` | 33 个 junction，每个指向一个技能原位置 | ✅ |
| `roots/` | 3 个根 junction（dsh / agents / obsidian），本机管理视图 | ❌ gitignored |
| `skills.sources.json` | 每个技能的来源映射（机器可读） | ✅ |
| `setup-links.ps1` | 重建 junction 的脚本 | ✅ |
| `source-manifest.csv` | 技能来源归属（历史记录） | ✅ |
| `bundles/obsidian-skills/` | 上游包元数据，**不是技能**，不参与扫描 | ✅ |
| `AGENTS.md` / `README.md` | 本文件 / 面向人的说明 | ✅ |

## 常用操作

### 改技能前先查：改哪个位置

**技能实体在源位置，不在本仓库。** 先查来源：

```powershell
cd F:\Users\Anicomig\Documents\workspace\anicomig-skills

# 查单个技能
(Get-Content .\skills.sources.json -Raw | ConvertFrom-Json).skills.'<技能名>'

# 列出全部来源
$m = Get-Content .\skills.sources.json -Raw | ConvertFrom-Json
$m.skills.PSObject.Properties | ForEach-Object {
  "{0,-34} {1,-10} {2}" -f $_.Name, $_.Value.source, $_.Value.path
}
"共 $($m.skills.PSObject.Properties.Name.Count) 个"
```

| 来源键 | 实际路径 |
|---|---|
| `dsh` | `F:\Users\Anicomig\.dsh\skills\<技能名>` |
| `agents` | `C:\Users\Anicomig\.agents\skills\<技能名>` |
| `obsidian` | `F:\Users\Anicomig\Documents\ObsidianNoteLibrary\.agents\skills\<技能名>` |

### 关键：改仓库 == 改源位置

`skills/<技能名>/` 是 junction，**你写进去的文件实际落在源位置**。所以：

- 在仓库里改文件 → 改的是源目录的文件 ✅
- 在源目录改文件 → 仓库侧立即同步 ✅
- 两者是**同一份数据**，git 也照样能看到改动

⚠️ 唯一的例外：**在仓库里新建同名目录**会遮蔽 junction（链接失效 + git 可能重复收两份内容）。**改内容随便改，建目录不行。**

### 修改已有技能

直接改源位置的文件即可，仓库侧自动同步：

```powershell
# 改 F:\Users\Anicomig\.dsh\skills\everything-cli\SKILL.md
cd F:\Users\Anicomig\Documents\workspace\anicomig-skills
git status        # 应显示 M skills/everything-cli/SKILL.md
git add -A; git commit -m "docs: update everything-cli"; git push
```

订阅者在插件里点 **刷新 → 查看更新** 即可拿到。

⚠️ 若同名技能在多个来源根都有（仓库只收了 `.dsh` 那份），改另一份**不会进仓库**。

### 新增技能

**在原位置创建，然后建链接 —— 不复制文件。**

```powershell
# 1. 在原位置建技能（选一个来源根）
mkdir F:\Users\Anicomig\.dsh\skills\my-new-skill
#    ... 写 SKILL.md ...

# 2. 在仓库建 junction（脚本会读 skills.sources.json，需要先登记来源）
#    编辑 skills.sources.json 加入：
#    "my-new-skill": { "source": "dsh", "path": "F:\\Users\\Anicomig\\.dsh\\skills\\my-new-skill" }

cd F:\Users\Anicomig\Documents\workspace\anicomig-skills
powershell -ExecutionPolicy Bypass -File .\setup-links.ps1

# 3. 提交推送
git add -A; git commit -m "feat: add my-new-skill"; git push
```

⚠️ `setup-links.ps1` 会把**实体目录改名成 `<name>.backup`** 再建链接。确认新链接正常后手动删除 `.backup`。

### 重新 clone / 换机器后

```powershell
powershell -ExecutionPolicy Bypass -File .\setup-links.ps1
```

`skills.sources.json` 里的路径是绝对路径，换机器需改成新路径；脚本有「按 roots + 技能名拼装」的回退逻辑可容错。

## 硬性约束

### 1. 技能命名（不满足则插件显示「无效」，无法安装）

| 要求 | 规则 |
|---|---|
| `SKILL.md` | 任意层级目录下的 `SKILL.md` 都会被识别为技能 |
| YAML frontmatter | 首行 `---`，有闭合 `---` |
| `name` 必填 | 匹配 `^[a-z0-9]+(?:-[a-z0-9]+)*$`（纯小写 kebab-case），≤100 字符，非 Windows 保留名 |
| `description` 必填 | 非空 |
| 目录名 = `name` | 强烈建议一致 |

`SKILL.md` ≤ 256 KiB；单技能 ≤ 1000 文件、≤ 64 MiB。

### 2. 行尾统一 LF

`.gitattributes` 已配置 `* text=auto eol=lf`。源目录里有些文件是 CRLF，git 归一化后入库为 LF，**`git status` 可能显示 M 但 `git diff` 为空** —— 这是假 diff，属正常。

若确需消除：`git add --renormalize .`

### 3. 不要动源目录里的实体文件

本仓库只持有链接。**删除仓库里的 junction 不会删除源目录的文件**（junction 删除只删链接），但**在仓库里新建同名实体目录会遮蔽链接**。

### 4. 排除编译产物

`__pycache__/`、`*.pyc` 已在 `.gitignore`。源目录里 `vault-sync/scripts/__pycache__/` 会被 junction 带进来，靠 gitignore 挡掉。

### 5. 脚本编码

`setup-links.ps1` **必须带 UTF-8 BOM**。Windows PowerShell 5.1 读无 BOM 的 UTF-8 会按 ANSI 解码，中文变乱码并报「字符串缺少终止符」。

```powershell
[IO.File]::WriteAllText($p, $text, [Text.UTF8Encoding]::new($true))  # true = 带 BOM
```

### 6. 仓库是公开的

技能内容会推到公开 GitHub 仓库。**提交前确认没有敏感信息**（路径、token、内部文档）。

## 验证方法

改完别只靠肉眼，用插件自己的代码验证：

```powershell
$f = "$env:TEMP\verify.mjs"
$code = @'
import { pathToFileURL } from "node:url";
process.env.DSH_HOME = process.env.TEMP + "\\dshverify";
const PLUGIN = "F:\\Users\\Anicomig\\.dsh\\profiles\\web\\node_modules\\@michengai\\dsh-skills-manager";
const u = (p) => pathToFileURL(PLUGIN + p).href;
const { createRepositoryManager } = await import(u("\\lib\\repositories.js"));
const mgr = createRepositoryManager({ probeRemote: false, log: async () => {}, registeredWorkspaces: () => [] });
const added = await mgr.add({ url: "F:\\Users\\Anicomig\\Documents\\workspace\\anicomig-skills", subdirectory: "skills" });
const r = await mgr.refresh({ id: added.id });
console.log("技能数:", r.skills.length, "无效:", r.skills.filter(s=>!s.valid).length);
'@
[IO.File]::WriteAllText($f, $code, [Text.UTF8Encoding]::new($false))
node $f
```

期望：**33 个技能，无效 0**。

插件代码位置：`F:\Users\Anicomig\.dsh\profiles\web\node_modules\@michengai\dsh-skills-manager\lib\`
（`repositories.js` 扫描逻辑、`repository-git.js` 检出逻辑、`core.js` frontmatter 解析）

## 常见坑速查

| 现象 | 原因 | 处理 |
|---|---|---|
| `git status` 显示 M 但 `git diff` 空 | CRLF/LF 归一化假 diff | 正常，忽略 |
| 插件扫到 0 个技能 | `SKILL.md` 缺 frontmatter / name 非法 / 缺 description | 看插件显示的「无效」原因 |
| 插件扫不到某个技能 | `SKILL.md` 不在 `/SKILL.md` 结尾的位置 | 技能必须以 `SKILL.md` 为文件名 |
| `es.exe` 搜 `C:\Users\Anicomig\.dsh\skills` 返回 0 | Everything 只索引真实路径 | 用 `F:\Users\Anicomig\.dsh\skills` |
| `git add` 后 junction 变成两份内容 | junction 建在了**仓库内**且指向仓库内目录 | junction 必须建在仓库外，或用 `.gitignore` 排除 |
| 订阅者装某技能报「同名技能已存在」 | 目标位置已有同名技能 | 插件的保护机制，先卸载旧的 |
| junction 不见了 | 重新 clone 过 | 跑 `setup-links.ps1` |
| 改了 `~/.agents/skills` 里的同名技能但仓库没变化 | 仓库只收了 `.dsh` 那份 | 先查 `skills.sources.json` 确认来源 |
| 在仓库里新建目录后链接失效 | 同名目录遮蔽了 junction | 删掉该目录，用 `setup-links.ps1` 重建 |
| PowerShell 脚本报「字符串缺少终止符」 | 缺 UTF-8 BOM | 见上文约束 5 |

## 相关链接

- 仓库：https://github.com/Anicomig/anicomig-skills
- 插件源码：https://github.com/MichengAI/dsh-skills-manager
- 上游 Obsidian 技能包：https://github.com/kepano/obsidian-skills （MIT，Steph Ango）
