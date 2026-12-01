import Foundation
import TGitCore
import TGitKit

/// 进程内的 git 服务入口。
///
/// 全 App 共用一个 `GitExecutor`：它内部只保存 git 路径与环境变量，本身无状态，
/// 多实例没有收益，反而会重复探测 git 位置。
enum GitService {
    static let executor: GitExecutor? = GitExecutor()

    static var isAvailable: Bool { executor != nil }

    static func repository(at root: URL) -> GitRepository? {
        guard let executor else { return nil }
        return GitRepository(root: root, executor: executor)
    }

    /// 从一个可能是子目录的路径找到仓库根。
    static func resolveRepositoryRoot(startingAt url: URL) async -> URL? {
        guard let executor else { return nil }
        let repository = GitRepository(root: url, executor: executor)
        return await repository.topLevel()
    }
}
