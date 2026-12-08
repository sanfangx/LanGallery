import Foundation
import Photos

enum PhotoSaveError: LocalizedError {
    case permissionDenied
    case fileMissing
    case failed(Error)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "没有系统相册写入权限，请在 iPhone「设置 → 隐私与安全性 → 照片」中允许 LanGallery 添加照片。"
        case .fileMissing:
            return "图片尚未下载完成，请稍后重试。"
        case .failed(let err):
            return "保存失败：\(err.localizedDescription)"
        }
    }
}

enum PhotoLibrarySaver {
    /// Writes raw image/GIF bytes directly into Apple Photos so GIF animation, EXIF, and transparency remain 100% lossless.
    static func saveFile(at fileURL: URL, originalFilename: String) async throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw PhotoSaveError.fileMissing
        }

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw PhotoSaveError.permissionDenied
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = originalFilename
                options.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: fileURL, options: options)
            }
        } catch {
            throw PhotoSaveError.failed(error)
        }
    }
}
