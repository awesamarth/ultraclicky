//
//  SpeechNameHints.swift
//  leanring-buddy
//
//  Names the user is likely to say, given to speech recognition as contextual strings: installed apps and
//  what is on the Desktop. Without them Apple's recognizer heard "da Vinci resolved", "after image" and
//  "Jeff Drive".
//

import Foundation

enum SpeechNameHints {
    /// Contextual strings given to the recognizer at most.
    static let limit = 100

    /// Installed apps (also one folder down in /Applications: "DaVinci Resolve/DaVinci Resolve.app").
    static let appNames: [String] = {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var names = Set<String>()
        for dir in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", "\(home)/Applications"] {
            for item in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                if item.hasSuffix(".app") {
                    names.insert(String(item.dropLast(4)))
                } else if dir == "/Applications", !item.hasPrefix("("),
                          let inner = try? fm.contentsOfDirectory(atPath: "\(dir)/\(item)") {
                    for app in inner where app.hasSuffix(".app") { names.insert(String(app.dropLast(4))) }
                }
            }
        }
        return names.sorted()
    }()

    /// Desktop items, words split ("AFTERIMAGE-v7.mp4" -> "AFTERIMAGE v7" and "AFTERIMAGE"). Read each time.
    static func desktopNames() -> [String] {
        let fm = FileManager.default
        let desktop = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let items = ((try? fm.contentsOfDirectory(at: desktop, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .prefix(40)
        var names: [String] = []
        for url in items {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let stem = isDir ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
            let words = stem.split(whereSeparator: { "-_. ".contains($0) }).map(String.init)
            guard !words.isEmpty else { continue }
            names.append(words.joined(separator: " "))
            if words.count > 1, words[0].count >= 4 { names.append(words[0]) }
        }
        return names
    }
}
