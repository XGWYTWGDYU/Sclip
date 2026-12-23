import AppKit

/// Tells when the macOS screenshot tool (⇧⌘4, ⇧⌘5) is waiting for the user, so that panels which normally close on a
/// click or when the pointer leaves can stay open and be captured.
@MainActor
enum SystemScreenshot {
    static var isActive: Bool {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.screencaptureui").map(\.processIdentifier))
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return false }
            // The thumbnail that floats in the corner after a screenshot does not count.
            return max(bounds.width, bounds.height) > 350
        }
    }
}
