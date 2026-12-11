# TortoiseGit Mac

把 Windows 上 TortoiseGit 的使用方式搬到 macOS 的 Finder：

- **Finder 角标**：九种状态（冲突 / 删除 / 修改 / 新增 / 未跟踪 / 忽略 / 只读 / 子模块 / 正常）
- **Finder 右键菜单**：40+ 个动作，分组与顺序对齐 TortoiseGit
- **工作台主窗口**：左侧仓库列表（脏文件数、分支），右侧改动分组列表（双击开差异）+ 提交/同步/日志/版本图快捷入口；通道与心跳等排障信息收在「诊断」页；没有仓库时是三步引导（开扩展 → 加仓库 → 看角标）
- **菜单栏常驻**：菜单栏显示待提交改动总数，点开可跳转任一仓库、刷新、退出
- **长任务通知**：克隆 / 推送 / 拉取等超过 3 秒的操作结束时，若窗口不在最前面，发一条系统通知（含仓库名与耗时）
- **浅色 / 深色**：语义配色统一走 `Palette`（动态 `NSColor`），差异、日志、同步、提交共用一套「新增绿 / 删除红 / 重命名蓝」；字号有紧凑 / 标准 / 舒适三档
- **增量扫描**：FSEvents 带着路径来，只对变动路径跑 `git status -- <paths>`，结果并进上一次的全量结果；`.git/`、忽略规则文件变更或路径太多时自动退回全量
- **原生对话框**：提交、日志、差异、同步、还原、设置、Blame、版本图、引用日志、仓库浏览器、分支、标签、合并、变基、储藏、子模块、补丁、导出、克隆、冲突解决

整个项目零外部依赖，用 SwiftPM + 脚本组装 `.app` / `.appex`，不需要 Xcode 工程。
App 图标是设计稿：母版 `Resources/AppIcon-master.png`，`make icon-from-master` 出 iconset → icns。
没有用 SF Symbols——Apple 的许可不允许把 SF Symbols 用作 App 图标。
`scripts/make-icon.swift` 里还留着一版纯手绘的矢量龟（`make icon`），没有源图时可以用它兜底。

## 快速开始

```bash
make doctor     # 环境自检（工具链 / 签名证书 / git）
make build      # 构建 build/TortoiseGitMac.app
make install    # 安装到 ~/Applications 并注册 Finder 扩展
make test-all   # 单元测试 + 真实 git 集成测试
make icon-from-master            # 从设计稿母版重出图标（当前图标走这条）
make icon       # 上手绘矢量龟（CoreGraphics 画的那版，兜底用）
make icon-from-image SRC=图.png  # 用任意现成的图转图标（自动裁白 + 加圆角底板）
```

安装后需要手动做一件事：**系统设置 → 通用 → 登录项与扩展 → 访达扩展 → 勾选 TortoiseGit Finder 扩展**。
macOS 不允许程序代用户启用扩展。

### 主窗口什么时候出现

主 App 是常驻的辅助进程，**从 Finder 右键菜单打开对话框时不会顺带弹出控制面板**——
那时进程可能刚被 URL 唤起，SwiftUI 会顺手建一个主窗口，这个窗口会被自动收起来，只留你要的对话框。

只有这几种情况会看到控制面板：双击 App 启动、点 Dock 图标、菜单「TortoiseGit → 打开主窗口」（⌘0）、
以及点菜单栏图标里的「打开主窗口」。

主窗口默认落在**工作台**：左边是仓库与各自的改动数，右边是选中仓库的分组改动列表，双击一行直接开差异。
通道、心跳、派发日志这些排障信息切到顶部的**诊断**页看——它们不再是首屏。

### 设置里能改什么

「设置 → 通用」：外观（跟随系统 / 浅色 / 深色，立即对所有窗口生效）、文字大小（紧凑 / 标准 / 舒适，主窗口即时生效，独立对话框下次打开时套用）、扫描节流（0.2–2 秒，大仓库调大以减少磁盘占用）、日志每页条数、长任务通知（系统里把这个 App 的通知关掉时，这一行会直接提示并给出一键跳转）。
「设置 → 仓库」：每个仓库可以单独开关角标（关掉只影响角标，右键菜单仍在）。
「设置 → 差异」：忽略空白 / 行尾 / 大小写、字号、Tab 宽度、空白符显示、保存前备份。

界面里的字号都写成基准值（10 / 10.5 / 11…），实际大小由 `TGType.size(_:)` 按档位换算并按半点对齐；
颜色一律用 `Palette.addedText` 这类语义名，别在视图里写 `Color(red:green:blue:)`——那套值只在浅色背景上成立。

## 架构

```
FinderSync 扩展（沙盒）             主 App（不沙盒）
├─ 读 mmap 角标索引（只读）          ├─ 唯一跑 git 的地方（StatusEngine / GitRepository）
├─ 右键菜单 → 签名 URL             ├─ 写角标索引
└─ 绝不 fork git                   └─ 所有对话框
        │                                  ▲
        └── tortoisegit://verb?root=… ─────┘
```

三条关键约束：

1. **扩展是沙盒的，主 App 不是**。沙盒里 fork git 会被直接拒绝，所以状态计算全在主 App。
2. **一个文件只能有一个角标**。装了其他同步工具时可能互相覆盖，这是系统限制。
3. **File Provider 目录（iCloud 云盘 / Dropbox / OneDrive）不显示第三方角标**，检测到会提示。

## 菜单与功能对照

完整对照表见 [docs/feature-matrix.md](docs/feature-matrix.md)。

常用动词（与 TortoiseGitProc 的 `/command:` 命名一致）：

| 动词 | 窗口 |
| --- | --- |
| `commit` | 提交（分组勾选、自动暂存、修补上次提交） |
| `log` / `revisiongraph` | 日志 / 版本图（泳道算法绘制） |
| `diff` / `diffprev` / `unified` | 差异（内置统一差异渲染；折叠未改动段 / 查找 / 定位条 / 显示空白；右栏可直接改工作树文件并保存，支持逐块采用、另存为、导出补丁；冲突文件可在此窗口完成三方合并；二进制文件改用按偏移逐字节对照：十六进制 + ASCII 并排、不同的字节高亮、可只看差异处，图像文件直接并排看图） |
| `blame` | 逐行归属（按作者着色、可过滤） |
| `reflog` | 引用日志（可重置到任意记录） |
| `repobrowser` | 仓库浏览器（任意提交的树 + 文件预览 + 导出） |
| `properties` | 属性（磁盘 / 内容 / 索引 / 最近提交 / 属性 / 忽略规则） |
| `branch` / `switch` | 分支管理（创建 / 切换 / 删除 / 重命名 / 设置上游） |
| `tag` | 标签（轻量 / 附注、推送、删除本地与远程） |
| `merge` | 合并（--no-ff / --squash、冲突提示、中止） |
| `rebase` | 变基（普通 + 交互式：保留 / 压缩 / 丢弃 / 改写信息） |
| `stash` | 储藏（推送 / 应用 / 弹出 / 删除 / 预览差异） |
| `submodule` | 子模块（添加 / 更新 / 同步 / 反初始化；差异详情看两侧提交与快进 / 回退判定） |
| `createpatch` / `applypatch` | 补丁（git apply / git am / 三方合并） |
| `export` | 导出（zip / tar） |
| `clone` | 克隆（分支 / 深度 / 子模块 / 裸仓库） |
| `init` | 创建仓库 |
| `resolve` | 冲突解决（逐块采用我方 / 对方 / 两者，三方对比，结果预览） |
| `ignore` | 忽略（写 .gitignore，已跟踪的自动 `rm --cached`） |
| `clean` | 清理（先预演再删除） |
| `rename` / `delete` | 重命名（`git mv`）/ 删除（入废纸篓或仅取消跟踪） |

## 本地化

界面文案走 `Sources/TortoiseGitMac/L10n.swift`：`L10n.t("key", "中文兜底")`。
表在 `Resources/<lang>.lproj/Localizable.strings`，由 `scripts/build-app.sh` 直接拷进
`Contents/Resources`（不走 SwiftPM 资源包：那会多一层 bundle，签名和扩展读取都跟着复杂）。

兜底是刻意设计：漏配的语言显示中文原文，不会在界面上出现 `workbench.empty.title`。

```bash
make l10n      # 已迁移 key 数 / 未迁移的中文字面量（按文件排序）
```

当前状态：主窗口、三步引导、分组标题这批已接（表内 40 条，含英文）。对话框文案仍是
硬编码中文，约 1500 处，按 `make l10n` 的清单逐窗口迁——每迁一个窗口，zh-Hans 表补 key，
en 表顺手补翻译，两侧都有兜底，不会出现半截界面。

## 调试

```bash
tgitctl snapshot ~/repo        # 结构化状态
tgitctl graph ~/repo 20        # 版本图（ASCII）
tgitctl blame ~/repo 文件      # 逐行归属
tgitctl tree ~/repo HEAD src   # 树浏览
tgitctl props ~/repo 文件      # 属性
tgitctl branches ~/repo
tgitctl tags ~/repo
tgitctl stash ~/repo
tgitctl dispatch 40            # 右键菜单点击链路的落盘日志
```

主 App 内「设置 → 诊断」页可以一键写扩展心跳、查看日志；「帮助」页有完整的角标排障顺序。

## 已知限制

- 一个文件只能有一个角标；File Provider 目录无法显示角标。
- 增量扫描按「事件路径」裁剪范围，忽略目录内部的改动会直接跳过（本来也不显示角标）；跨目录的大范围改名超过 256 条时退回全量。
- 交互式变基不支持 `edit`（停下来改内容）：GUI 进程没有终端，改成 `pick + exec git commit --amend` 实现改写信息。
- 合并 / 变基冲突需要到「解决冲突」窗口处理，不支持外挂 TortoiseMerge 式的三窗格合并工具链。
- 公证（notarization）需要 Apple 开发者账号，脚本已就绪，见 `scripts/make-dmg.sh`。
