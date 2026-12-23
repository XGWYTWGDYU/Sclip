import Foundation

/// Persistent user data belongs to Application Support, never to the source checkout or app bundle.
struct AppPaths {
    static let current = AppPaths(home: FileManager.default.homeDirectoryForCurrentUser)
    let home: URL
    var applicationSupport: URL { home.appendingPathComponent("Library/Application Support/Sclip", isDirectory: true) }
    var caches: URL { home.appendingPathComponent("Library/Caches/app.sclip.mac", isDirectory: true) }
    var clipboard: URL { applicationSupport.appendingPathComponent("Clipboard", isDirectory: true) }
    var captures: URL { caches.appendingPathComponent("Captures", isDirectory: true) }
    var shelf: URL { caches.appendingPathComponent("Shelf", isDirectory: true) }

    func prepare() throws {
        for directory in [applicationSupport, caches, clipboard, captures, shelf] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}
