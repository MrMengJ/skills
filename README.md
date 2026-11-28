# Skills

A collection of reusable [Agent Skills](https://github.com/agentskills/agentskills) for use with Claude Code and other Agent Skills-compatible harnesses.

## Structure

```
skills/
  <category>/
    <skill-name>/
      SKILL.md
```

Each skill directory holds a `SKILL.md` (frontmatter + instructions), optionally alongside `scripts/`, `references/`, `assets/`. Format follows the [Agent Skills spec](https://github.com/agentskills/agentskills).

## 引入第三方 skill

第三方 skill 默认不放进本仓库，由 `npx skills` 安装管理。只有确需修改时才引入，并且要先征得用户同意、说明理由。

1. 下载上游到临时目录，只取 skill 本身需要的文件（`SKILL.md`、`references/`、`scripts/`、`assets/`、LICENSE），不取 README、测试和宣传图。
2. 放进 `skills/<分类>/<名字>/`，保留 LICENSE，单独提交为基线。提交信息写明来源、版本和上游 commit。
3. 每类修改单独提交，提交信息写明改了什么、为什么。
4. 在仓库根的 `third-party.lock.json` 登记来源、上游 commit、基线提交、包含和排除的路径，并在下面的列表里注明来源和修改。
5. 上游更新时：从基线提交拉分支，放入新快照并提交，再合并回主线；冲突逐块决定取舍。
6. 查看相对上游的全部改动：`git diff <baselineCommit> HEAD -- skills/<分类>/<名字>`。

## Skills

### Design

- **[oil-ui](./skills/design/oil-ui/SKILL.md)**: 界面设计流程：先探索几个风格不同的方向并排对比，选定后按真实截图迭代、独立评审。来自 MIT 协议的 [oil-oil/oil-ui](https://github.com/oil-oil/oil-ui)（0.23.0），已修改：只能手动调用，删除版本检查和推广内容，版权声明见目录内 LICENSE。
- **[ux-writing](./skills/design/ux-writing/SKILL.md)**: 界面文案的写作和检查：写带界面的功能时先列出要写的文字再动手，写完从代码里取出文案逐条检查、请没看过代码的读者复述，给出改前改后对照表。只在用户或工作流点名时使用。
- **[visual-companion](./skills/design/visual-companion/SKILL.md)**: 浏览器可视化协作工具：在本地网页里展示方案、收集用户点选，支持多轮迭代。脚本来自 MIT 协议的 [obra/superpowers](https://github.com/obra/superpowers)（v6.4.2；该脚本在 v6.1.0–v6.4.2 完全相同），SKILL.md 按其中 brainstorming 的视觉协作部分重写。已修改：内部标识改名为 visual-companion、去掉品牌和遥测请求、去掉 4 小时闲置退出、单选可取消并记录整组选择状态、修复页面内容含 `$&` 这类序列时被替换模式破坏的问题。版权声明见目录内 LICENSE。

### Documentation

- **[repo-wiki](./skills/documentation/repo-wiki/SKILL.md)**: 为任意代码项目生成结构化 wiki，支持 4 类受众（维护者 / 使用者 / 新人 / 业务方）和多种项目形态。

### Media

- **[video-lens](./skills/media/video-lens/SKILL.md)**: 总结 YouTube 视频：取视频原语言的字幕（没有字幕时可在本机转写），用中文写摘要、要点和带时间戳的大纲，生成带内嵌播放器的网页报告。基于 MIT 协议的 [kar2phi/video-lens](https://github.com/kar2phi/video-lens) 修改，版权声明见目录内 LICENSE。
- **[bilibili-lens](./skills/media/bilibili-lens/SKILL.md)**: 总结哔哩哔哩视频：不登录账号，下载音频后在本机转写（仅支持 Apple 芯片的 Mac），校对同音字错误，用中文写摘要、要点和带时间点的大纲，存成 Markdown。支持多集视频和 b23.tv 短链；输出不进 video-lens-gallery 的图库。部分写法参考 MIT 协议的 [kar2phi/video-lens](https://github.com/kar2phi/video-lens)，版权声明见目录内 LICENSE。
- **[video-lens-gallery](./skills/media/video-lens-gallery/SKILL.md)**: video-lens 的配套图库：浏览、搜索已保存的视频报告，重建报告索引。来自 [kar2phi/video-lens](https://github.com/kar2phi/video-lens)，未修改，版权声明见目录内 LICENSE。

### Memory

- **[agent-memory](./skills/memory/agent-memory/SKILL.md)**: 全局记忆（`~/.agents/memory/`）的维护规范：何时提议、公共还是专属、文件格式与写法要求，写完后用 `~/.agents/sync.sh` 同步到各工具。

### Workflow

- **[long-task-guard](./skills/workflow/long-task-guard/SKILL.md)**: 后台长任务的看守：用固定的启动器 `guard.py` 拉起命令，进度文件一段时间没有新增行（现成命令可用 `--count-output`，以它自己的输出为进展）就杀掉整个进程组、重跑一次，仍卡住就标「未验证」；写数据的步骤卡住时不杀，交给人。用于起后台命令、批处理、评测、串联多步脚本，或要写等待循环时。
