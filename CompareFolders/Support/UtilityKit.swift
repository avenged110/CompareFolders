// MARK: - UtilityKit.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
/// Helpers that draw nothing themselves: the login item, the log file's monitor, and Apple's
/// private SF Symbols with a public fallback.
///
/// STANDARDIZED HELPERS — one file, in every project. An app hooks in from its own code and
/// never edits this file.
///
/// CONTENTS
/// ────────
///   1. LoginItemManager — `isEnabled` and `setEnabled(_:)`, the app as a login item. Its
///                         checkbox is ControlKit's `LaunchAtLoginToggle`.
///   2. LogFileMonitor   — an observable that knows whether the log file exists. ControlKit's
///                         `SettingsLoggingSection` gates its buttons on it.
///   3. PrivateSymbol    — `PrivateSymbol.image(_:fallback:)` and `.nsImage(_:fallback:)`: a glyph
///                         from Apple's private symbol set (CoreGlyphsPrivate), or a public
///                         SF Symbol when this system doesn't have it.
///
/// Controls live in ControlKit, windows and panels in WindowKit, menus in MenuKit.
///
/// Needs DebugLogKit (`Loggable`, `Logger`), for sections 1 and 2.
///
/// Private symbols:
///
///   PrivateSymbol.image("bluetooth", fallback: "antenna.radiowaves.left.and.right")  // SwiftUI
///   PrivateSymbol.nsImage("appstore", fallback: "questionmark.app.fill")             // AppKit
///   PrivateSymbol.isAvailable("ethernet")                       // whether the private one exists

import AppKit
import SwiftUI
import ServiceManagement
import System /// FileDescriptor, for the log directory monitor

// MARK: - ━━━━━━━━━━ 1. LoginItemManager ━━━━━━━━━━

/// Thin wrapper around `SMAppService` for launch-at-login control.
@MainActor
public enum LoginItemManager: Loggable {
    public nonisolated static let logTag = "[LoginItemManager]"

    /// The live system state. Query this rather than caching, since the user can change it
    /// in System Settings while the app is running.
    public static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    public static func setEnabled(_ enabled: Bool) {
        let status = SMAppService.mainApp.status
        /// `.notFound` counts as off: there is nothing registered to remove, and
        /// `unregister()` would only throw.
        let isOff = status == .notRegistered || status == .notFound
        if (enabled && status == .enabled) || (!enabled && isOff) {
            log("Launch at login already \(enabled ? "enabled" : "disabled") — no changes required.")
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
                log("Launch at login enabled successfully.")
            } else {
                try SMAppService.mainApp.unregister()
                log("Launch at login disabled successfully.")
            }
        } catch {
            log("ERROR: Failed to update launch at login to \(enabled ? "enabled" : "disabled") — \(error.localizedDescription)",
                level: .error)
        }
    }
}

// MARK: - ━━━━━━━━━━ 2. LogFileMonitor ━━━━━━━━━━

/// Watches the log file's parent directory and publishes whether the log file currently
/// exists, so Reveal/Clear buttons enable and disable reactively.
///
/// It watches the DIRECTORY, not the file: the file may not exist yet, and a monitor on a
/// non-existent path never fires.
@MainActor
@Observable
public final class LogFileMonitor: Loggable {
    public nonisolated static let logTag = "[LogFileMonitor]"

    public private(set) var logFileExists: Bool = false

    private var source: (any DispatchSourceFileSystemObject)?

    public init() {}

    /// Isolated, so it can read `source` directly. A release on the main actor (the usual
    /// case: SwiftUI dropping the owning view's state) runs it inline; a release elsewhere
    /// runs it on the main actor shortly after.
    isolated deinit {
        source?.cancel()
    }

    public func start() { start(retriesRemaining: 3, delay: 0.5) }

    public func stop() {
        source?.cancel()
        source = nil
    }

    /// Re-reads the file's existence without restarting the monitor — call after clearing
    /// or deleting the log from a button action.
    public func refresh() {
        logFileExists = FileManager.default.fileExists(atPath: Logger.safeLogFileURL.path)
    }

    /// `retriesRemaining` is threaded through so a failing open cannot re-arm a fresh
    /// budget each attempt — retrying via the public `start()` would turn a persistently
    /// unopenable directory into an unbounded retry chain.
    private func start(retriesRemaining: Int, delay: TimeInterval) {
        stop()

        /// Resolved once: `safeLogFileURL` can do FileManager work on a cold cache.
        let logFileURL = Logger.safeLogFileURL
        logFileExists = FileManager.default.fileExists(atPath: logFileURL.path)

        let path = logFileURL.deletingLastPathComponent().path
        guard let descriptor = try? FileDescriptor.open(FilePath(path), .readOnly,
                                                        options: .eventOnly) else {
            log("Failed to open log directory for monitoring: \(path)", level: .warning)
            scheduleRestart(retriesRemaining: retriesRemaining, delay: delay)
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor.rawValue,
            eventMask: [.attrib, .delete, .rename, .write],
            queue: .main)

        /// The handler runs on `DispatchQueue.main`, so `MainActor.assumeIsolated` bridges
        /// that guarantee into the actor system without an async hop. Flags are read through
        /// `self.source` rather than by capturing `source`, which would retain-cycle
        /// (source → handler → source).
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = self.source?.data ?? []
                self.logFileExists = FileManager.default.fileExists(
                    atPath: Logger.safeLogFileURL.path)
                if flags.contains(.rename) || flags.contains(.delete) {
                    /// The watched directory went away. A fresh situation rather than a
                    /// continuation of a failing attempt, so the budget starts over.
                    self.stop()
                    self.scheduleRestart(retriesRemaining: 3, delay: 0.5)
                }
            }
        }

        /// Runs on the source's own queue, and closes the descriptor it captured — which is
        /// why no descriptor is stored on self.
        source.setCancelHandler { try? descriptor.close() }

        source.resume()
        self.source = source
    }

    /// Retries after the source could not be established.
    ///
    /// Gated on nothing but a re-attempt: a retry only happens when the DIRECTORY could not
    /// be opened, in which case the file cannot exist either, so testing for the file would
    /// never recover. Resolving the log URL creates the directory as a side effect, which is
    /// what makes a bare retry likely to succeed.
    private func scheduleRestart(retriesRemaining: Int, delay: TimeInterval) {
        guard retriesRemaining > 0 else {
            log("Giving up on re-establishing the log directory monitor.", level: .warning)
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            /// A `start()` that already succeeded in the meantime makes this retry moot.
            guard let self, self.source == nil else { return }
            self.start(retriesRemaining: retriesRemaining - 1, delay: delay * 2.0)
        }
    }
}

// MARK: - ━━━━━━━━━━ 3. PrivateSymbol ━━━━━━━━━━
///
/// Glyphs from Apple's private symbol set, the CoreGlyphsPrivate bundle inside the private
/// SFSymbols framework, for the few things the public set has no glyph for (`bluetooth`,
/// `ethernet`, `appstore`). The bundle is private, so it may move or lose a glyph in any macOS
/// update: every lookup names a public SF Symbol to use instead, and never comes back empty
/// because of it.
///
/// Images are template images, so they take the foreground style (SwiftUI) or the content tint
/// (AppKit) like a public symbol. One difference: the SwiftUI image is drawn from an NSImage,
/// so it doesn't size itself from `.font`; make it `.resizable()` and give it a frame, or pass
/// `pointSize`.

enum PrivateSymbol {
    /// The bundle, resolved once. Nil on a system where it has moved.
    static let bundle: Bundle? = Bundle(
        path: "/System/Library/PrivateFrameworks/SFSymbols.framework/Versions/A/Resources/CoreGlyphsPrivate.bundle")

    /// Whether the private glyph `name` exists on this system.
    static func isAvailable(_ name: String) -> Bool { privateImage(name) != nil }

    /// The private glyph `name`, or the public SF Symbol `fallback` if it doesn't exist here,
    /// configured with `configuration` when one is given.
    static func nsImage(_ name: String, fallback: String, accessibilityDescription: String? = nil,
                        configuration: NSImage.SymbolConfiguration? = nil) -> NSImage? {
        guard var image = privateImage(name)
                ?? NSImage(systemSymbolName: fallback, accessibilityDescription: accessibilityDescription) else { return nil }
        if let configuration, let configured = image.withSymbolConfiguration(configuration) { image = configured }
        image.isTemplate = true
        if let accessibilityDescription { image.accessibilityDescription = accessibilityDescription }
        return image
    }

    /// The private glyph `name` as a SwiftUI image, or `Image(systemName: fallback)` if it doesn't
    /// exist here. `pointSize` and `weight` configure the private glyph, which `.font` doesn't reach.
    static func image(_ name: String, fallback: String, pointSize: CGFloat? = nil,
                      weight: NSFont.Weight = .regular) -> Image {
        guard var image = privateImage(name) else { return Image(systemName: fallback) }
        if let pointSize, let configured = image.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) {
            image = configured
        }
        image.isTemplate = true
        return Image(nsImage: image).renderingMode(.template)
    }

    /// Looked up once per name: a miss is remembered too, so a missing glyph costs one lookup.
    @MainActor private static var cache: [String: NSImage?] = [:]

    private static func privateImage(_ name: String) -> NSImage? {
        let lookup = { () -> NSImage? in
            guard let bundle else { return nil }
            return NSImage(symbolName: name, bundle: bundle, variableValue: 0)
        }
        // Off the main actor, look it up each time rather than share the cache across threads.
        guard Thread.isMainThread else { return lookup() }
        return MainActor.assumeIsolated {
            if let cached = cache[name] { return cached?.copy() as? NSImage }
            let found = lookup()
            cache[name] = .some(found)
            return found?.copy() as? NSImage
        }
    }
}
