import Foundation

/// The app was called Lecture Transcribe before 1.7.0. Copies installed then update in place (the old update helper
/// swaps the new version in under the old file name), so the app renames its own file to `Hearsay.app` as it quits.
/// Not while it's running: macOS keeps loading the app's files (ffmpeg, the voice's Metal shaders) from where it
/// started. Not while an update is being swapped in, since the helper replaces the app where it is.
enum AppBundleName {
    static let oldFileName = "Lecture Transcribe.app"
    static let fileName = "Hearsay.app"

    /// Set while quitting to let the update helper swap in a new version, which then renames itself the next time.
    @MainActor static var isReplacingApp = false

    /// Where the app at `appURL` should be moved, or nil to leave it: it isn't named the old way, macOS is running it
    /// from a temporary location (or a disk image, which can't be written), or a Hearsay is already beside it.
    static func renamedURL(for appURL: URL, fileManager: FileManager = .default) -> URL? {
        guard appURL.lastPathComponent == oldFileName, !appURL.path.contains("/AppTranslocation/") else { return nil }
        let folder = appURL.deletingLastPathComponent()
        let renamed = folder.appendingPathComponent(fileName, isDirectory: true)
        guard !fileManager.fileExists(atPath: renamed.path), fileManager.isWritableFile(atPath: folder.path) else { return nil }
        return renamed
    }

    /// Renames the app at `appURL` to `Hearsay.app` when it's still named the old way. Returns where it is now. A
    /// rename that fails (no permission) leaves it as it is, to try again next time.
    @discardableResult
    static func renameIfNeeded(_ appURL: URL, fileManager: FileManager = .default) -> URL {
        guard let renamed = renamedURL(for: appURL, fileManager: fileManager) else { return appURL }
        do {
            try fileManager.moveItem(at: appURL, to: renamed)
            return renamed
        } catch {
            return appURL
        }
    }
}
