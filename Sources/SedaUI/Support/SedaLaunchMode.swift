import Foundation

/// Which launch flags run Seda on demo data instead of the real Application Support folder.
public enum SedaLaunchMode {
    /// `--render-preview` writes screenshots of the UI and quits. It always runs on demo data:
    /// on 2026-12-10 a debug build run with it (and no `--demo`) loaded the real config and
    /// meetings, renamed a speaker in a real meeting, and re-saved config.json without the
    /// settings that build did not know.
    public static let demoFlags: Set<String> = ["--demo", "--render-preview"]

    public static func isDemo(arguments: [String]) -> Bool {
        arguments.contains { demoFlags.contains($0) }
    }
}
