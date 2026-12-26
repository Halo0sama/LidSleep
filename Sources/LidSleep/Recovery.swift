import Foundation
import os

/// 接管前持久化标记。独立子进程在父进程退出、管道关闭后负责回收。
final class Recovery {
    private static let directory = URL.applicationSupportDirectory.appendingPathComponent("LidSleep")
    private static let marker = directory.appendingPathComponent("takeover.pending")
    private static let log = Logger(subsystem: "com.halo.lidsleep", category: "recovery")
    private var lock: Int32 = -1
    private var guardian: Process?
    private var writer: FileHandle?
    private var armed = false

    func acquire() -> Bool {
        if lock >= 0 { return true }
        do { try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true) }
        catch { return false }
        let fd = open(Self.directory.appendingPathComponent("monitor.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
        lock = fd
        armed = FileManager.default.fileExists(atPath: Self.marker.path)
        return true
    }

    var pending: Bool { armed }

    func arm() -> Bool {
        if guardian?.isRunning != true {
            guard let executable = Bundle.main.executableURL else { return false }
            let child = Process(), pipe = Pipe()
            child.executableURL = executable
            child.arguments = ["--recover-on-eof"]
            child.standardInput = pipe
            do { try child.run() } catch { return false }
            writer = pipe.fileHandleForWriting
            guardian = child
        }
        guard !armed else { return true }
        do {
            try Data("active".utf8).write(to: Self.marker, options: .atomic)
            armed = true
            return true
        } catch { return false }
    }

    func disarm() {
        if armed { try? FileManager.default.removeItem(at: Self.marker) }
        armed = false
    }

    func finish() {
        if lock >= 0 { close(lock); lock = -1 }
        try? writer?.close()
        writer = nil
    }

    static func watch() {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        let recovery = Recovery()
        defer { recovery.finish() }
        for _ in 0..<10 {
            if recovery.acquire() {
                guard recovery.pending else { return }
                if ClamshellControl.setLidSleepDisabled(false) {
                    recovery.disarm()
                    log.notice("异常退出后已恢复合盖策略")
                    return
                }
            }
            usleep(250_000)
        }
        log.error("未能恢复策略，保留恢复记录")
    }
}
