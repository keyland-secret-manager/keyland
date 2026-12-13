import Foundation
import Darwin

/// `agent.log` 的轮转。launchd 只把 stdout/stderr 指到这个文件，没人轮转它：常驻半年就是几十 MB，
/// 而 `keyland agent status` 指给人看的偏偏就是它 —— 长到没人翻的日志等于没有日志。
///
/// 做法是进程自己接管：打开我们选的文件、`dup2` 到 fd 1/2，之后写 stdout/stderr 的都进这个文件，
/// 轮转（改名 → 重开 → 再 `dup2`）也就能由我们做。不带 `--log-file` 时完全不接管，前台
/// `keyland serve` 照旧打在终端上（把前台的输出偷偷搬进文件比不打还烦人）。
///
/// plist 里的 `StandardOutPath` 仍然留着：`dup2` 之前那一段（dyld 报错、Swift 运行时还没起来就崩）
/// 只有 launchd 那份文件收得到。
public enum AgentLog {
    public enum Failure: Swift.Error, CustomStringConvertible {
        case open(path: String, errno: Int32)

        public var description: String {
            switch self {
            case .open(let path, let e): return "打不开日志文件 \(path)：\(String(cString: strerror(e)))"
            }
        }
    }

    /// 单个文件的上限。加上留的那一份 `.1`，`agent.log*` 一共不超过 2 MiB
    public static let maxBytes = 1 << 20
    public static let rotatedSuffix = ".1"

    private static let lock = NSLock()
    /// `start` 过了才 true：那时 fd 1/2 指着这个文件，轮转必须把它们接过去
    private static var attached = false

    /// 把 fd 1/2 换到 `path`（0600、追加）。立刻查一次大小：上一辈子留下的文件可能早就超限了。
    public static func start(path: String) throws {
        lock.lock(); defer { lock.unlock() }
        let fd = try openForAppend(path)
        // stdout 改按行缓冲：全缓冲会让崩在前面的那几行留在缓冲区里不见天日，
        // 无缓冲则是每条 print 一次系统调用（tick 每 30 秒都在打东西，签名一行也打一行）
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IOLBF, 0)
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)   // 1 与 2 上已经是同一个 open file description
        attached = true
        _ = rotateUnsafe(path: path)
    }

    /// 超上限就轮转，返回有没有轮转。tick 里调（那是唯一会长期打日志的进程）。
    @discardableResult
    public static func rotateIfNeeded(path: String, maxBytes: Int = maxBytes) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return rotateUnsafe(path: path, maxBytes: maxBytes)
    }

    /// 该不该换：正好等于上限不换（"超过"才是超限，边界留给测试钉住）；量不到不换（宁可继续写）
    static func shouldRotate(size: Int?, maxBytes: Int = maxBytes) -> Bool {
        guard let size else { return false }
        return size > maxBytes
    }

    static func fileSize(_ path: String) -> Int? {
        var st = stat()
        return stat(path, &st) == 0 ? Int(st.st_size) : nil
    }

    private static func rotateUnsafe(path: String, maxBytes: Int = maxBytes) -> Bool {
        guard shouldRotate(size: fileSize(path), maxBytes: maxBytes) else { return false }
        guard rename(path, path + Self.rotatedSuffix) == 0 else { return false }
        // 改名之后 fd 1/2 还指着老 inode，所以下一次 dup2 不是顺手，是必须
        guard let fd = try? openForAppend(path) else { return false }
        if attached {
            dup2(fd, STDOUT_FILENO)
            dup2(fd, STDERR_FILENO)
        }
        close(fd)
        return true
    }

    private static func openForAppend(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
        guard fd >= 0 else { throw Failure.open(path: path, errno: errno) }
        // 创建时的 mode 会被 umask 削一刀，建完再定一次（库里各处都是这个做法）
        fchmod(fd, 0o600)
        return fd
    }
}
