.DEFAULT_GOAL := help
SHELL := /bin/bash

.PHONY: help doctor build install release dmg icon verify test test-all demo l10n clean

help:
	@echo "TortoiseGit Mac"
	@echo ""
	@echo "  make doctor     环境自检（工具链 / 签名证书 / git 定位）"
	@echo "  make build      构建 Debug 版 .app（含 Finder 扩展）"
	@echo "  make release    构建 Release 版（启用 hardened runtime）"
	@echo "  make install    构建 + 安装到 ~/Applications + 注册 Finder 扩展"
	@echo "  make dmg        构建 Release 并打 dmg（可选公证：NOTARY_PROFILE=...）"
	@echo "  make icon       重新生成 App 图标（Resources/AppIcon.icns）"
	@echo "  make verify     逐层校验签名与扩展嵌入"
	@echo "  make test       跑全部单元测试（不 fork 进程）"
	@echo "  make test-all   跑单元测试 + 真实 git 集成测试"
	@echo "  make demo       生成一个包含全部 git 状态的演示仓库"
	@echo "  make l10n       本地化进度：已迁移 key、未迁移的中文字面量"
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

verify:
	@bash scripts/verify-signature.sh debug

# --disable-swift-testing 不是洁癖：
# 本机 Swift 6.0 的 swift-testing 运行器在测试用例 fork 过 git 子进程后
# 不会正常退出（测试全过但不返回），关掉它之后 swift test 才能拿到退出码。
test:
	@swift test --disable-sandbox --disable-swift-testing \
		--filter "StatusEngineParseTests|UnifiedDiffParserTests|GitRepositoryLogParseTests|SideBySideDiffTests|InlineDifferTests|DiffOptionsTests|WorktreeCodecTests|EditableDocumentTests|DiffModeArgumentsTests|DiffDisplayItemTests|DiffBlockApplierTests|ConflictMarkersTests|SubmoduleDiffTests|PushOptionsTests|PushPreflightTests|RemoteEndpointTests|PushAccessProbeTests|PushFailureHintTests"

test-all:
	@swift test --disable-sandbox --disable-swift-testing

l10n:
	@python3 scripts/localization-status.py

demo:
	@bash scripts/make-demo-repo.sh

clean:
	@rm -rf build .build
	@echo "已清理 build/ 与 .build/"
