import Foundation

/// FinderSync 扩展的进程入口。
///
/// 普通 App 的入口是 main → NSApplicationMain，而 appex 的入口是 Foundation 的
/// `NSExtensionMain`：它读取 Info.plist 里的 `NSExtensionPrincipalClass`，
/// 建立 XPC 监听并把我们的 `FinderSync` 实例化出来。
///
/// Xcode 模板通过构建设置 `LD_ENTRY_POINT = NSExtensionMain` 达到同样效果；
/// 用 SwiftPM 时没有这个设置，所以显式转发一次。
///
/// `NSExtensionMain` 在 Foundation.tbd 里导出，但没有公开头文件，只能自己声明。
@_silgen_name("NSExtensionMain")
private func TGNSExtensionMain(
    _ argc: Int32,
    _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32

exit(TGNSExtensionMain(CommandLine.argc, CommandLine.unsafeArgv))
