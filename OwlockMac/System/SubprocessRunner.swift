import Foundation

struct SubprocessResult: Sendable, Equatable {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// 安全的外部子进程执行器：
/// - 使用 `DispatchGroup` 并发排空 `stdout` 与 `stderr` 双管道，杜绝输出超过管道缓冲上限时父子进程互相死锁；
/// - 始终将 `standardInput` 重定向至 `/dev/null`，防止子进程等待终端输入而挂起。
enum SubprocessRunner {

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    @discardableResult
    static func run(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil
    ) throws -> SubprocessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            try? outPipe.fileHandleForReading.close()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            try? errPipe.fileHandleForReading.close()
            group.leave()
        }

        group.wait()
        proc.waitUntilExit()

        let stdout = String(data: outBox.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: errBox.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SubprocessResult(status: proc.terminationStatus, stdout: stdout, stderr: stderr)
    }

    /// 静默执行外部进程（将 stdin / stdout / stderr 全部重定向到 `/dev/null`），返回进程退出码。
    @discardableResult
    static func runQuiet(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil
    ) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }
}
