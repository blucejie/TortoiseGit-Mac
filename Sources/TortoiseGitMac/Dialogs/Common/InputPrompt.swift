import AppKit
import TGitCore
import TGitKit

/// 单行 / 双行文本输入弹窗。
///
/// 用 `NSAlert` 而不是 SwiftUI sheet：这类"问一个名字就继续"的交互在几个窗口里都要用，
/// 塞进每个 View 里各写一份 `@State` 与 `.sheet` 会让视图状态越堆越多，
/// 而且多文件窗口里 sheet 挂在哪个层级容易搞错。模态弹窗没有这些问题。
enum InputPrompt {

    /// 一个输入框。返回 nil 表示用户取消。
    static func text(title: String,
                     message: String,
                     placeholder: String,
                     initial: String = "",
                     confirm: String = L10n.t("common.ok", "确定"),
                     validate: ((String) -> String?)? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.placeholderString = placeholder
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        // 校验不通过就重新弹，而不是关掉弹窗再报错——名字输错时重来一次最烦
        while true {
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let value = field.stringValue.trimmingCharacters(in: .whitespaces)
            if let complaint = validate?(value) {
                alert.informativeText = complaint
                continue
            }
            guard !value.isEmpty else {
                alert.informativeText = L10n.t("prompt.required", "不能为空")
                continue
            }
            return value
        }
    }

    /// 多行输入（提交信息用）。
    ///
    /// 单行 `NSTextField` 会把换行吃掉——提交信息有「标题 + 空行 + 正文」的固定结构，
    /// 硬压成一行等于毁掉格式，所以这里换成 NSTextView。
    static func multiline(title: String,
                          message: String,
                          initial: String,
                          confirm: String = L10n.t("common.ok", "确定")) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 110))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true

        let textView = NSTextView(frame: scroll.bounds)
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        textView.string = initial
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = textView

        while true {
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let value = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                alert.informativeText = L10n.t("prompt.commitMessageRequired", "提交信息不能为空")
                continue
            }
            return value
        }
    }

    /// 名字 + 说明两个输入框（建标签用：说明为空即轻量标签）。
    static func nameAndNote(title: String,
                            message: String,
                            namePlaceholder: String,
                            notePlaceholder: String,
                            confirm: String = L10n.t("common.ok", "确定"),
                            validate: ((String) -> String?)? = nil) -> (name: String, note: String)? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))

        let nameField = NSTextField(frame: NSRect(x: 0, y: 26, width: 300, height: 22))
        nameField.placeholderString = namePlaceholder
        let noteField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        noteField.placeholderString = notePlaceholder

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 52))
        container.addSubview(nameField)
        container.addSubview(noteField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = nameField

        while true {
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
            if let complaint = validate?(name) {
                alert.informativeText = complaint
                continue
            }
            guard !name.isEmpty else {
                alert.informativeText = L10n.t("prompt.nameRequired", "名字不能为空")
                continue
            }
            return (name, noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// 引用名（分支 / 标签）的基本合法性检查。
/// 不追求复刻 `git check-ref-format` 的全部规则，只拦那些 git 会拒绝、且用户能看懂的。
enum RefNameRules {
    static func complaint(for name: String) -> String? {
        if name.isEmpty { return L10n.t("prompt.nameRequired", "名字不能为空") }
        if name.contains(" ") { return L10n.t("refName.noSpaces", "名字里不能有空格") }
        if name.hasPrefix("-") { return L10n.t("refName.leadingDash", "名字不能以 - 开头") }
        if name.hasPrefix("/") || name.hasSuffix("/") { return L10n.t("refName.slashEdge", "名字不能以 / 开头或结尾") }
        if name.contains("..") { return L10n.t("refName.doubleDot", "名字里不能出现 ..") }
        let forbidden = CharacterSet(charactersIn: "~^:?*[\\")
        if name.rangeOfCharacter(from: forbidden) != nil {
            return L10n.t("refName.forbidden", "名字里不能包含 ~ ^ : ? * [ \\ 这些字符")
        }
        return nil
    }
}

/// 提交级的「问一次参数再执行」流程。
///
/// 日志窗口与版本图都要这套菜单，弹窗逻辑抽在这里，两边各自只提供"怎么执行"。
enum CommitPrompt {

    /// 在某个提交上创建分支：先问名字，再问要不要切过去。
    static func createBranch(at commit: CommitEntry,
                             apply: @escaping (_ name: String, _ checkout: Bool) -> Void) {
        guard let name = InputPrompt.text(
            title: L10n.t("commitPrompt.branchOn", "在 %@ 上创建分支", [commit.shortHash]),
            message: L10n.t("commitPrompt.branchOnMessage", "起点就是这个提交本身（%@）。", [commit.subject]),
            placeholder: L10n.t("commitPrompt.newBranchPlaceholder", "新分支名"),
            confirm: L10n.t("common.create", "创建"),
            validate: RefNameRules.complaint(for:)
        ) else { return }

        let alert = NSAlert()
        alert.messageText = L10n.t("commitPrompt.checkoutQuestion", "创建后要切换过去吗？")
        alert.informativeText = L10n.t("commitPrompt.checkoutMessage", "不切换的话，当前分支和暂存区都不动。")
        alert.addButton(withTitle: L10n.t("commitPrompt.createAndCheckout", "创建并切换"))
        alert.addButton(withTitle: L10n.t("commitPrompt.createOnly", "只创建"))
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))
        let response = alert.runModal()
        guard response != .alertThirdButtonReturn else { return }
        apply(name, response == .alertFirstButtonReturn)
    }

    /// 在某个提交上打标签：说明留空 = 轻量标签。
    static func createTag(at commit: CommitEntry,
                          apply: @escaping (_ name: String, _ message: String?) -> Void) {
        guard let input = InputPrompt.nameAndNote(
            title: L10n.t("commitPrompt.tagOn", "在 %@ 上打标签", [commit.shortHash]),
            message: L10n.t("commitPrompt.tagOnMessage", "说明留空 = 轻量标签；填了说明 = 附注标签（会记录创建者与时间）。"),
            namePlaceholder: L10n.t("commitPrompt.tagNamePlaceholder", "标签名，例如 v1.2.0"),
            notePlaceholder: L10n.t("commitPrompt.tagNotePlaceholder", "说明（可留空）"),
            confirm: L10n.t("common.create", "创建"),
            validate: RefNameRules.complaint(for:)
        ) else { return }
        apply(input.name, input.note.isEmpty ? nil : input.note)
    }
}

