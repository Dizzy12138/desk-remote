#if os(macOS)
import Darwin
import Foundation

/// Repair an existing registration only. Check the supplied credentials against
/// the trusted service without enrolling or importing settings from a backup.
public enum HostIdentityRestore {
    private static var stateFile: URL { URL.applicationSupportDirectory.appending(path: "DeskRemote/agent.json") }

    public static func fromBackup(_ backup: URL, serviceURL: String) async throws {
        try await fromBackup(backup, serviceURL: serviceURL, stateFile: stateFile, authority: .live)
    }

    public static func fromLegacy(serviceURL: String, recover: (String) throws -> String) async throws {
        try await fromLegacy(serviceURL: serviceURL, stateFile: stateFile, authority: .live, recover: recover)
    }

    struct Authority {
        let device: (String, String) async throws -> DeskDeviceRegistration
        let controller: (String, String) async throws -> UUID?

        static var live: Self {
            Self(device: { try await DeskAPI(server: $0, key: $1).deviceRegistration() },
                 controller: { try await DeskAPI(server: $0, key: $1).verifiedControllerRegistrationID() })
        }

        fileprivate func verify(_ profile: Profile) async throws {
            guard let key = profile.credential else { throw Failure.incomplete }
            do {
                let state = try await device(profile.server, key)
                guard state.state == .approved, let id = state.id, UUID(uuidString: id) == profile.id else {
                    throw Failure.denied
                }
                if profile.needsController {
                    try Task.checkCancellation()
                    guard let key = profile.controllerKey,
                          try await controller(profile.server, key) == profile.id else { throw Failure.denied }
                }
            } catch is CancellationError { throw CancellationError() }
            catch let failure as Failure { throw failure }
            catch DeskError.unauthorized { throw Failure.denied }
            catch is URLError { throw Failure.offline }
            catch { throw Failure.unverified }
        }
    }

    static func fromBackup(_ backup: URL, serviceURL: String, stateFile file: URL, authority: Authority) async throws {
        try await restore(file, serviceURL: serviceURL, authority: authority) { current, fields in
            guard backup.isFileURL, backup.host?.isEmpty != false else { throw Failure.unsafe }
            let fd = open(backup.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw Failure.unsafe }
            defer { close(fd) }
            let saved = try Profile.read(contents(fd))
            guard current.id == saved.id, current.server.utf8.elementsEqual(saved.server.utf8) else {
                throw Failure.mismatch
            }
            return fields.map { $0 == .device ? saved.credential : saved.controllerKey }
        }
    }

    static func fromLegacy(serviceURL: String, stateFile file: URL, authority: Authority, afterSwap: () throws -> Void = {},
                           recover: (String) throws -> String) async throws {
        try await restore(file, serviceURL: serviceURL, authority: authority, afterSwap: afterSwap) { _, fields in
            let path = file.standardizedFileURL.path
            return try fields.map { field in try recover("\(field.rawValue):\(path)") }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case unsafe, invalid, mismatch, complete, incomplete, changed, write, recovery
        case denied, offline, unverified
        var errorDescription: String? {
            switch self {
            case .denied: "凭据未获批准，或不属于本机原有的设备 ID。未保存任何密钥。"
            case .offline: "暂时无法连接原登记服务。请检查网络后重试，未保存任何密钥。"
            case .unverified: "登记服务未能验证全部凭据。请稍后重试，原身份未改变。"
            case .unsafe: "无法安全打开身份文件。请选择本机用户拥有的普通文件，不能使用链接。"
            case .invalid: "身份文件格式不正确，或设备尚未完成登记。原身份已保留。"
            case .mismatch: "服务地址或设备 ID 与本机登记不一致，未恢复任何密钥。"
            case .complete: "本机登记已包含所需密钥，无需恢复。"
            case .incomplete: "未找到全部所需密钥，已保留原身份。"
            case .changed: "本机身份正在更新或已发生变化，请稍后重试。"
            case .write: "无法保存恢复后的身份。已保留原文件，请检查可用空间和文件权限。"
            case .recovery: "恢复期间检测到其他写入，已保留现场。请勿重新登记，请联系管理员检查。"
            }
        }
    }

    fileprivate enum Field: String {
        case device, controller
        var key: String { self == .device ? "credential" : "controllerKey" }
    }

    // Decode the same fields as the agent, but permit the missing keys being repaired.
    fileprivate struct Profile: Decodable, Equatable {
        let id: UUID
        let server, name: String
        let address, pendingInvitation, localConnectionPassword: String?
        let awaitingApproval, deploymentRegistered, hostOnlyDeployment: Bool?
        let credential, controllerKey: String?

        static func read(_ data: Data) throws -> Self {
            guard let profile = try? JSONDecoder().decode(Self.self, from: data),
                  profile.awaitingApproval != true, profile.pendingInvitation == nil,
                  (try? DeskAPI(server: profile.server)) != nil else { throw Failure.invalid }
            return profile
        }

        var needsController: Bool { deploymentRegistered == true && hostOnlyDeployment != true }
        fileprivate var missing: [Field] {
            func empty(_ key: String?) -> Bool {
                key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            }
            var fields = [Field]()
            if empty(credential) { fields.append(.device) }
            if needsController && empty(controllerKey) {
                fields.append(.controller)
            }
            return fields
        }
    }

    private static let limit = 65_536
    private static func metadata(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.unsafe }
        return info
    }

    private static func contents(_ fd: Int32) throws -> Data {
        let info = try metadata(fd)
        guard info.st_size > 0, info.st_size <= limit else { throw Failure.invalid }
        var bytes = Data(count: Int(info.st_size) + 1)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == info.st_size else { throw Failure.changed }
        bytes.removeLast()
        return bytes
    }

    private static func sameFile(_ directory: Int32, _ entry: String, _ file: Int32) -> Bool {
        var named = stat(), held = stat()
        return fstatat(directory, entry, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            fstat(file, &held) == 0 && named.st_dev == held.st_dev && named.st_ino == held.st_ino
    }

    private static func restore(_ file: URL, serviceURL: String, authority: Authority,
                                afterSwap: () throws -> Void = {},
                                obtain: (Profile, [Field]) throws -> [String?]) async throws {
        let folder = file.deletingLastPathComponent().path
        let name = "agent.json"
        guard file.isFileURL, file.lastPathComponent == name else { throw Failure.unsafe }
        let dir = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw Failure.unsafe }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw Failure.unsafe
        }
        let old = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard old >= 0 else { throw Failure.unsafe }
        defer { close(old) }
        let original = try contents(old)
        let profile = try Profile.read(original)
        guard profile.server.utf8.elementsEqual(serviceURL.utf8) else { throw Failure.mismatch }
        let fields = profile.missing
        guard !fields.isEmpty else { throw Failure.complete }
        func unchanged(_ entry: String) -> Bool {
            var parent = stat()
            return lstat(folder, &parent) == 0 && parent.st_dev == info.st_dev && parent.st_ino == info.st_ino &&
                sameFile(dir, entry, old) && (try? contents(old)) == original
        }
        // Preserve unknown metadata. Reject ambiguous JSON that decodes differently
        // with the agent's decoder and the object representation used for merging.
        guard var values = try? JSONSerialization.jsonObject(with: original) as? [String: Any],
              let normalized = try? JSONSerialization.data(withJSONObject: values),
              try Profile.read(normalized) == profile else { throw Failure.invalid }
        try Task.checkCancellation()
        let keys = try obtain(profile, fields)
        guard unchanged(name) else { throw Failure.changed }
        guard keys.count == fields.count else { throw Failure.incomplete }
        for (field, value) in zip(fields, keys) {
            guard let value, (1...1024).contains(value.utf8.count),
                  value.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.incomplete }
            values[field.key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .withoutEscapingSlashes]),
              data.count <= limit else { throw Failure.invalid }
        let merged = try Profile.read(data)
        guard merged.missing.isEmpty else { throw Failure.incomplete }
        try Task.checkCancellation()
        try await authority.verify(merged)
        try Task.checkCancellation()

        // Do not hold either agent lock while a user may be answering a prompt.
        func lock(_ name: String) throws -> Int32 {
            let fd = openat(dir, name, O_WRONLY | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw Failure.unsafe }
            do {
                _ = try metadata(fd)
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.changed }
                return fd
            } catch { close(fd); throw error }
        }
        let enrollment = try lock("enrollment.lock")
        defer { close(enrollment) }
        let state = try lock("state.lock")
        defer { close(state) }

        guard unchanged(name) else { throw Failure.changed }
        let temporary = ".restore-\(UUID().uuidString)"
        let replacement = openat(dir, temporary, O_RDWR | O_EXCL | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard replacement >= 0 else { throw Failure.write }
        defer {
            if sameFile(dir, temporary, replacement) { unlinkat(dir, temporary, 0) }
            close(replacement)
        }
        guard fchmod(replacement, 0o600) == 0,
              data.withUnsafeBytes({ write(replacement, $0.baseAddress, $0.count) }) == data.count,
              fsync(replacement) == 0, try contents(replacement) == data else { throw Failure.write }
        try Task.checkCancellation()
        // A swap keeps the displaced inode recoverable until it has also been checked.
        func swap() -> Bool { renameatx_np(dir, temporary, dir, name, UInt32(RENAME_SWAP)) == 0 }
        guard unchanged(name), sameFile(dir, temporary, replacement), swap() else { throw Failure.changed }
        do {
            try afterSwap()
            try Task.checkCancellation()
            guard unchanged(temporary), sameFile(dir, name, replacement),
                  try contents(replacement) == data else { throw Failure.changed }
            guard unlinkat(dir, temporary, 0) == 0 else { throw Failure.write }
        } catch {
            // Never overwrite a newer writer if it won a race after the swap.
            guard sameFile(dir, name, replacement), (try? contents(replacement)) == data,
                  swap() else { throw Failure.recovery }
            throw error
        }
    }
}
#endif
