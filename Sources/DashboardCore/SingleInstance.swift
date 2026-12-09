import Foundation

/// 同じ保存先を使うアプリを1つにするための使用権（288番 2.、252番の Codex の意見）。
/// 鍵のファイルに flock をかけ、持っているあいだは、ほかのアプリは取れない。アプリが終わる（落ちる）と OS が外す。
/// 子（Claude・Codex）には引き継がない（O_CLOEXEC）。子が残っていても、アプリが終われば次のアプリが取れる。
/// 取るのは、直接の組の部品（DirectSource）を作る前（作った時点で取り次ぎの見回りが始まるため）。
public final class SingleInstance {
    public static var defaultURL: URL {
        PairStore.defaultURL.deletingLastPathComponent().appendingPathComponent("app.lock")
    }

    public enum Outcome {
        /// 取れた。手放すまで（この値が消えるまで）持ち続ける
        case acquired(SingleInstance)
        /// ほかのアプリが持っている。pid は鍵のファイルに書かれた持ち主（書かれる前・読めないときは nil）
        case heldByOther(pid: Int32?)
    }

    public struct OpenError: Error, CustomStringConvertible {
        public let code: Int32
        public var description: String { "使用権の鍵のファイルを開けませんでした（\(String(cString: strerror(code)))）" }
    }

    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close(fd)
    }

    public static func acquire(at url: URL = defaultURL) throws -> Outcome {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OpenError(code: errno) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            // 持ち主の PID を書く（2つ目のアプリが、前に出す窓を探すため）
            let text = "\(getpid())\n"
            ftruncate(fd, 0)
            _ = text.withCString { pwrite(fd, $0, strlen($0), 0) }
            return .acquired(SingleInstance(fd: fd))
        }
        let code = errno
        defer { close(fd) }
        guard code == EWOULDBLOCK else { throw OpenError(code: code) }
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = pread(fd, &buffer, buffer.count, 0)
        let pid = count > 0
            ? Int32(String(decoding: buffer[0..<count], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            : nil
        return .heldByOther(pid: pid)
    }
}
