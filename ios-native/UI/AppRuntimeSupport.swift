import Foundation
import Network
import Security
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Photos)
import Photos
#endif

#if os(iOS)
extension Notification.Name {
    static let videoScribeSharedIdleDelta = Notification.Name("com.videoscribe.sharedIdleTimerDelta")
}

/// Shared reference-counted idle-timer + background-task coordinator across all iOS tools.
@MainActor
final class AppKeepAlive {
    private static var activeCount = 0
    private static var coordinatorToken: NSObjectProtocol?

    static func installSharedIdleCoordinator() {
        guard coordinatorToken == nil else { return }
        coordinatorToken = NotificationCenter.default.addObserver(
            forName: .videoScribeSharedIdleDelta,
            object: nil,
            queue: nil
        ) { notification in
            guard let payload = notification.object as? NSMutableDictionary,
                  let delta = payload["delta"] as? Int else { return }
            let applyDelta = {
                if delta > 0 {
                    incrementIdleDisable()
                } else if delta < 0 {
                    decrementIdleDisable()
                }
                payload["handled"] = true
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { applyDelta() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { applyDelta() }
                }
            }
        }
    }

    @MainActor
    final class Token {
        private final class State: @unchecked Sendable {
            let lock = NSLock()
            var expired = false
            var ended = false
            var taskID: UIBackgroundTaskIdentifier = .invalid

            func store(_ id: UIBackgroundTaskIdentifier) -> UIBackgroundTaskIdentifier {
                lock.withLock {
                    if expired || ended { return id }
                    taskID = id
                    return .invalid
                }
            }

            func takeTaskID(markingExpired: Bool = false) -> UIBackgroundTaskIdentifier {
                lock.withLock {
                    if markingExpired { expired = true }
                    let current = taskID
                    taskID = .invalid
                    return current
                }
            }

            func markEndedForCleanup() -> (needsIdleRelease: Bool, leftoverTask: UIBackgroundTaskIdentifier) {
                lock.withLock {
                    let cleanup = !ended
                    ended = true
                    let leftover = taskID
                    taskID = .invalid
                    return (cleanup, leftover)
                }
            }
        }

        private let state = State()
        private let name: String

        fileprivate init(name: String) {
            self.name = name
            AppKeepAlive.installSharedIdleCoordinator()
            AppKeepAlive.incrementIdleDisable()
            let stateBox = state
            let bgID = UIApplication.shared.beginBackgroundTask(withName: name) {
                let expiredID = stateBox.takeTaskID(markingExpired: true)
                if expiredID != .invalid {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(expiredID) }
                    } else {
                        DispatchQueue.main.sync {
                            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(expiredID) }
                        }
                    }
                }
            }
            let obsolete = state.store(bgID)
            if obsolete != .invalid {
                UIApplication.shared.endBackgroundTask(obsolete)
            }
        }

        func end() {
            let (shouldDecrement, id) = state.markEndedForCleanup()
            if id != .invalid {
                UIApplication.shared.endBackgroundTask(id)
            }
            if shouldDecrement {
                AppKeepAlive.decrementIdleDisable()
            }
        }

        deinit {
            let (needsCleanup, leftoverTask) = state.markEndedForCleanup()
            if leftoverTask != .invalid {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(leftoverTask) }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(leftoverTask) }
                    }
                }
            }
            if needsCleanup {
                Task { @MainActor in
                    AppKeepAlive.decrementIdleDisable()
                }
            }
        }
    }

    static func begin(name: String) -> Token {
        Token(name: name)
    }

    private static func incrementIdleDisable() {
        activeCount += 1
        if activeCount == 1 {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    private static func decrementIdleDisable() {
        guard activeCount > 0 else { return }
        activeCount -= 1
        if activeCount == 0 {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
#endif

/// Observes live device network reachability without blocking app startup.
@MainActor
final class NetworkReachabilityMonitor: ObservableObject {
    @Published private(set) var isOnline: Bool = true
    @Published private(set) var isExpensive: Bool = false

    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.videoscribe.network-monitor", qos: .utility)

    init() {
        let m = NWPathMonitor()
        self.monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let online = (path.status == .satisfied)
            let expensive = path.isExpensive
            Task { @MainActor [weak self] in
                self?.isOnline = online
                self?.isExpensive = expensive
            }
        }
        m.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}

/// Keychain-only secret store for user-supplied BYOK LLM API keys.
enum KeychainSecretStore: Sendable {
    private static let service = "com.videoscribe.private.local.byok"

    enum StoreError: LocalizedError {
        case unhandledStatus(OSStatus)
        var errorDescription: String? {
            switch self {
            case .unhandledStatus(let status):
                return "本机钥匙串读写失败（错误码 \(status)）。"
            }
        }
    }

    static func save(_ secret: String, account: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            delete(account: account)
            return
        }
        guard let data = trimmed.data(using: .utf8) else { return }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw StoreError.unhandledStatus(addStatus)
            }
            return
        }
        throw StoreError.unhandledStatus(updateStatus)
    }

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

#if os(iOS)
/// Saves lossless PNG images to Photos while preserving full alpha transparency.
enum PhotoLibraryImageSaver {
    static let permissionDeniedHint = "没有添加到相册的权限"

    enum ImageSaveError: LocalizedError, Equatable {
        case emptyData, permissionDenied, permissionRestricted, couldNotSave(String?)

        var errorDescription: String? {
            switch self {
            case .emptyData:
                return "图片数据为空，无法保存。"
            case .permissionDenied:
                return "没有添加到相册的权限。请在 iPhone“设置”中找到“自媒体助手”，允许添加照片后重试。"
            case .permissionRestricted:
                return "当前设备受系统限制，无法访问相册，请检查“屏幕使用时间”设置。"
            case .couldNotSave(let detail):
                if let detail, !detail.isEmpty {
                    return "保存图片到相册失败（\(detail)）。"
                }
                return "保存图片到相册失败，请检查手机剩余空间后重试。"
            }
        }
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        (error as? ImageSaveError) == .permissionDenied
    }

    static func savePNG(_ pngData: Data) async throws {
        guard !pngData.isEmpty else { throw ImageSaveError.emptyData }
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        switch authorization {
        case .authorized, .limited:
            break
        case .restricted:
            throw ImageSaveError.permissionRestricted
        default:
            throw ImageSaveError.permissionDenied
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.png.identifier
                request.addResource(with: .photo, data: pngData, options: options)
            }
        } catch {
            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ImageSaveError.couldNotSave(detail.isEmpty ? nil : detail)
        }
    }
}
#endif
