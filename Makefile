.DEFAULT_GOAL := help
SHELL := /bin/bash

.PHONY: help doctor build install release dmg icon icon-from-image icon-from-master verify test test-all demo l10n l10n-check clean

help:
	@echo "TortoiseGit Mac"
	@echo ""
	@echo "  make doctor     环境自检（工具链 / 签名证书 / git 定位）"
	@echo "  make build      构建 Debug 版 .app（含 Finder 扩展）"
	@echo "  make release    构建 Release 版（启用 hardened runtime）"
	@echo "  make install    构建 + 安装到 ~/Applications + 注册 Finder 扩展"
	@echo "  make dmg        构建 Release 并打 dmg（可选公证：NOTARY_PROFILE=...）"
	@echo "  make icon       重新生成 App 图标（CoreGraphics 手绘，Resources/AppIcon.icns）"
	@echo "  make icon-from-image SRC=图.png   用现成的图直接转图标（NO_PLATE=1 不加底板）"
	@echo "  make icon-from-master            从设计稿母版 AppIcon-master.png 重出图标"
	@echo "  make verify     逐层校验签名与扩展嵌入"
	@echo "  make test       跑全部单元测试（不 fork 进程）"
	@echo "  make test-all   跑单元测试 + 真实 git 集成测试"
	@echo "  make demo       生成一个包含全部 git 状态的演示仓库"
	@echo "  make l10n       本地化进度：已迁移 key、未迁移的中文字面量"
	@echo "  make l10n-check 本地化门禁：有未迁移或表格问题就失败"
	@echo "  make clean      清掉构建产物"
	@echo ""
	@echo "调试 CLI（不用启动 GUI）："
	@echo "  .build/debug/tgitctl snapshot <repo>   看结构化状态"
	@echo "  .build/debug/tgitctl log <repo> 20     看提交历史解析"
	@echo "  .build/debug/tgitctl diff <repo> head  看差异解析"
	@echo "  .build/debug/tgitctl config <repo>     看 git 配置读取"

doctor:
	@bash scripts/doctor.sh

build:
	@bash scripts/build-app.sh debug

release:
	@bash scripts/build-app.sh release

install:
	@bash scripts/dev-install.sh debug

dmg:
	@bash scripts/make-dmg.sh release

icon:
	@swift scripts/make-icon.swift

# 当前图标是设计稿（Resources/AppIcon-master.png）。改完母版跑这个重出，别再跑 make icon，
# 那条会用手绘版覆盖回去（旧的蓝龟图备份在 /tmp/AppIcon.handdrawn.icns，也还在 git 历史里）。
icon-from-master:
	@test -f Resources/AppIcon-master.png || { echo "缺少 Resources/AppIcon-master.png"; exit 1; }
	@swift scripts/icon-from-image.swift Resources/AppIcon-master.png --raw

# 手上已经有现成的图（官方 logo / 设计稿 png / svg）时走这条，不必重画
icon-from-image:
	@test -n "$(SRC)" || { echo "用法: make icon-from-image SRC=path/to/logo.png [NO_PLATE=1] [INSET=0.88]"; exit 1; }
	@swift scripts/icon-from-image.swift "$(SRC)" \
		$(if $(NO_PLATE),--no-plate,) $(if $(INSET),--inset $(INSET),)

verify:
	@bash scripts/verify-signature.sh debug

# --disable-swift-testing 不是洁癖：
# 本机 Swift 6.0 的 swift-testing 运行器在测试用例 fork 过 git 子进程后
# 不会正常退出（测试全过但不返回），关掉它之后 swift test 才能拿到退出码。
test: l10n-check
	@swift test --disable-sandbox --disable-swift-testing \
		--filter "StatusEngineParseTests|UnifiedDiffParserTests|GitRepositoryLogParseTests|SideBySideDiffTests|InlineDifferTests|DiffOptionsTests|WorktreeCodecTests|EditableDocumentTests|DiffModeArgumentsTests|DiffDisplayItemTests|DiffBlockApplierTests|ConflictMarkersTests|SubmoduleDiffTests|BinaryDiffTests|BinaryDiffFuzzTests|PushOptionsTests|PushPreflightTests|RemoteEndpointTests|PushAccessProbeTests|PushFailureHintTests|LocalizationTableTests|L10nTests"

test-all: l10n-check
	@swift test --disable-sandbox --disable-swift-testing

l10n:
	@python3 scripts/localization-status.py

l10n-check:
	@python3 scripts/localization-status.py --check

demo:
	@bash scripts/make-demo-repo.sh

clean:
	@rm -rf build .build
	@echo "已清理 build/ 与 .build/"
