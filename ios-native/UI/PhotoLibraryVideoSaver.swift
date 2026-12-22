import Foundation
import Photos

/// Add a copy to Photos without requesting access to the existing library.
struct PhotoLibraryVideoSaver: VideoSaving {
    func saveVideo(fileURL: URL) async throws {
        guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw PhotoSaveError.unreadableVideo
        }
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        switch authorization {
        case .authorized, .limited:
            break
        case .restricted:
            throw PhotoSaveError.permissionRestricted
        default:
            throw PhotoSaveError.permissionDenied
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: fileURL, options: nil)
            }
        } catch {
            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PhotoSaveError.couldNotSave(detail.isEmpty ? nil : detail)
        }
    }

    static let permissionDeniedHint = "没有添加到相册的权限"

    static func isPermissionDenied(_ error: Error) -> Bool {
        (error as? PhotoSaveError) == .permissionDenied
    }

    private enum PhotoSaveError: LocalizedError, Equatable {
        case unreadableVideo, permissionDenied, permissionRestricted, couldNotSave(String?)

        var errorDescription: String? {
            switch self {
            case .unreadableVideo:
                return "视频文件无法读取，请重新下载或选择。"
            case .permissionDenied:
                return "没有添加到相册的权限。请在 iPhone“设置”中找到“自媒体助手”，允许添加照片后重试。"
            case .permissionRestricted:
                return "当前设备受系统限制，无法访问相册，请检查“屏幕使用时间”或设备管理设置。"
            case .couldNotSave(let detail):
                if let detail, !detail.isEmpty {
                    return "相册无法保存此文件（\(detail)），请检查视频格式和手机剩余空间后重试。"
                }
                return "相册无法保存此文件，请检查视频格式和手机剩余空间后重试。"
            }
        }
    }
}
