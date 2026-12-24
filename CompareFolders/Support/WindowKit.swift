// MARK: - WindowKit.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
/// The windows and panels an app presents: its settings window, the lifetime of its main
/// window, open panels, and the About panel.
///
/// STANDARDIZED WINDOWS AND PANELS — one file, in every project. Per-app constants are
/// configuration values or defaulted parameters; an app hooks in from its own code and never
/// edits this file.
///
/// CONTENTS
/// ────────
///   1. SettingsWindow     — `SettingsWindowController`, described by a
///                           `SettingsWindowConfiguration`; the focus sink and the temporary
///                           main menu it uses. The rows inside it are ControlKit's.
///   2. MainWindowLifetime — ends the app when its main window closes.
///   3. OpenPanel          — `OpenPanelPresenter`, an async NSOpenPanel-as-a-sheet helper.
///   4. AboutPanel         — `AboutPanel.show()`: the standard About panel, with the bundled
///                           `Credits.html` read natively instead of through WebKit.
///
/// Each section opens with its own documentation. To jump to one, search for "━ 3." (its number).
///
/// Needs DebugLogKit (`Loggable`), for sections 1 and 2.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - ━━━━━━━━━━ 1. SettingsWindow ━━━━━━━━━━
///
/// A hand-built NSWindow hosting an NSTabViewController with `tabStyle = .toolbar`, a
/// locked content size, a title set once, and teardown on close — described by a
/// `SettingsWindowConfiguration` rather than rebuilt per app.
///
/// WHY NOT A SwiftUI `Settings` SCENE
/// ──────────────────────────────────
/// It reassigns the window title from the selected tab's `tabItem` label on every tab
/// change, with no public API to opt out. It also introduces an independent scene scope,
/// which duplicates menu commands (a second "Settings…" entry, an extra View/Help menu)
/// and does not inherit the app's environment.
///
/// WIRING IT UP
/// ────────────
///   private let settings = SettingsWindowController(
///       .init(title: "MyApp Settings",
///             contentSize: NSSize(width: 500, height: 398),
///             tabs: [
///                 .swiftUI(id: "general",  title: "General",  symbol: "gearshape") {
///                     GeneralTabView()
///                 },
///                 .swiftUI(id: "advanced", title: "Advanced", symbol: "gearshape.2") {
///                     AdvancedTabView()
///                 },
///             ]))
///
///   settings.open()                 // default tab
///   settings.open(tab: "about")     // a specific tab
///
/// A single-tab window needs no change of shape — pass one tab and set `tabBar: .hidden`;
/// the content is hosted directly, spending no toolbar band on an icon that is already
/// selected. An AppKit project passes `.viewController` tabs instead of `.swiftUI` ones;
/// everything else is identical.
///
/// SIZING TO CONTENT
/// ─────────────────
/// `contentSize:` states the content area outright. The alternative is to fix only the
/// width and let the height come from the tabs themselves:
///
///   .init(title: "MyApp Settings",
///         sizing: .fitToContent(width: 500),
///         tabs: [...])
///
/// Each tab's view is measured once, when the window is built, and the window takes the
/// height of the tallest — so a caption that gains a line moves the bottom edge instead of
/// leaving a hand-tuned constant one line short, and the tabs still share one size (the
/// window never resizes between them). It asks that a tab's content be top-aligned and
/// free to grow: `.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)`
/// with its own `edgePadding`, which is how every tab is built.
/// A tab that pins its own height (`.frame(height:)`) simply measures as that height.

// MARK: - Tab Specification

/// One tab: a stable id, its toolbar label and symbol, and how to build its content.
@MainActor
public struct SettingsTabSpec {
    /// Stable identity used by `open(tab:)` and `selectTab(_:)`. A String rather than an
    /// index, so reordering tabs cannot silently repoint a call site.
    public let id: String
    /// The toolbar label.
    public let title: String
    /// An SF Symbol name for the toolbar item. `nil` gives a label-only item.
    public let symbolName: String?
    /// Builds the tab's view controller. Called once, when the window is built. The flag
    /// is the window's `usesFocusSink` setting, so a SwiftUI tab can insert the sink only
    /// when the window wants it.
    public let makeViewController: (_ usesFocusSink: Bool) -> NSViewController

    public init(id: String, title: String, symbolName: String?,
                makeViewController: @escaping (_ usesFocusSink: Bool) -> NSViewController) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.makeViewController = makeViewController
    }

    /// A tab hosting a SwiftUI view, wrapped in `SettingsFocusSinkWrapper` when the
    /// window's `usesFocusSink` is on.
    public static func swiftUI<Content: View>(id: String, title: String,
                                              symbol: String? = nil,
                                              @ViewBuilder content: @escaping () -> Content)
    -> SettingsTabSpec {
        SettingsTabSpec(id: id, title: title, symbolName: symbol) { usesFocusSink in
            NSHostingController(
                rootView: SettingsFocusSinkWrapper(isActive: usesFocusSink, content: content))
        }
    }

    /// A tab hosting an AppKit view controller the project builds itself.
    public static func viewController(id: String, title: String, symbol: String? = nil,
                                      make: @escaping () -> NSViewController)
    -> SettingsTabSpec {
        SettingsTabSpec(id: id, title: title, symbolName: symbol) { _ in make() }
    }
}

// MARK: - Window Configuration

/// Everything a project can vary about the window, in one value.
@MainActor
public struct SettingsWindowConfiguration {

    /// Whether a toolbar tab bar is shown.
    public enum TabBar {
        /// `NSTabViewController` with `tabStyle = .toolbar` — the standard look.
        case toolbar
        /// No tab bar: the single tab's content is hosted directly in the window. Use
        /// this for a one-tab window rather than spending a band of window height on an
        /// icon that is already selected.
        case hidden
    }

    /// Where the window sits when first built.
    public enum Placement {
        /// `NSWindow.center()` — AppKit's own placement.
        case centered
        /// Horizontally centered, vertically raised above center — a settings window
        /// sitting dead-center reads as low, because the eye expects a dialog slightly
        /// above the midline.
        case raised
        /// Leave the window where AppKit puts it, or position it yourself in
        /// `onWindowDidBuild`.
        case none
    }

    /// The window title. Set once, at build time, and never reassigned — see the header.
    public var title: String

    /// How the content area — BELOW the titlebar — gets its size. Whichever way, the
    /// result is fixed: `contentMinSize` and `contentMaxSize` are both pinned to it.
    public enum ContentSizing {
        /// The stated size, as is.
        case fixed(NSSize)
        /// The stated width; the height of the tallest tab's content at that width,
        /// measured when the window is built, and never less than `minimumHeight`. See
        /// "SIZING TO CONTENT" in the header.
        case fitToContent(width: CGFloat, minimumHeight: CGFloat = 0)
    }

    public var sizing: ContentSizing

    /// Standard inset for tab content, exposed so tab views can use the same value
    /// without redefining it.
    public var edgePadding: CGFloat

    /// The tabs, in toolbar order.
    public var tabs: [SettingsTabSpec]

    /// Which tab `open()` selects when no tab is named. Defaults to the first.
    public var defaultTabID: String?

    public var tabBar: TabBar

    public var styleMask: NSWindow.StyleMask

    public var placement: Placement

    /// Insert an invisible focus trap ahead of each tab's controls, so AppKit's automatic
    /// first-responder assignment does not draw a focus ring nobody asked for on open.
    /// See `SettingsFocusSink` — focus is real, one Tab press behind the first control, so
    /// keyboard users still get a ring on the first Tab.
    public var usesFocusSink: Bool

    /// Install a minimal main menu (App/File/Edit/Window) while the window is open, and
    /// restore the original on close. Menu-bar-only (`LSUIElement`) apps need this: they
    /// have no menu bar of their own, and without it Cut/Copy/Paste and ⌘W do not work in
    /// the Settings window. Regular windowed apps should leave this off.
    public var installsTemporaryMainMenu: Bool

    /// Selector on `NSApp.delegate` that the temporary menu's "About <app>" item targets.
    /// Nil leaves the item pointing at AppKit's standard About panel.
    public var aboutMenuAction: Selector?

    /// Called after the window is built and before it is shown. The escape hatch for
    /// anything this configuration does not cover.
    public var onWindowDidBuild: ((NSWindow) -> Void)?

    /// Called when the selected tab changes, with the new tab's id — for per-tab setup
    /// such as starting a log-file monitor or re-querying the login-item state.
    public var onTabSelected: ((String) -> Void)?

    /// Called when the window becomes key. Used to re-check state that can change while
    /// the app is in the background (a login item toggled in System Settings).
    public var onWindowDidBecomeKey: (() -> Void)?

    /// Called when the window stops being key. The counterpart to `onWindowDidBecomeKey`,
    /// for work that should not continue while the window is not in front — stopping a
    /// file-system monitor rather than leaving it armed against a window nobody is
    /// looking at.
    public var onWindowDidResignKey: (() -> Void)?

    /// Called as the window closes, before the controller tears down its own state.
    public var onWindowWillClose: (() -> Void)?

    public static let defaultEdgePadding: CGFloat = 18

    public init(title: String,
                sizing: ContentSizing,
                tabs: [SettingsTabSpec],
                defaultTabID: String? = nil,
                edgePadding: CGFloat = SettingsWindowConfiguration.defaultEdgePadding,
                tabBar: TabBar = .toolbar,
                styleMask: NSWindow.StyleMask = [.titled, .closable],
                placement: Placement = .raised,
                usesFocusSink: Bool = true,
                installsTemporaryMainMenu: Bool = false,
                aboutMenuAction: Selector? = nil,
                onWindowDidBuild: ((NSWindow) -> Void)? = nil,
                onTabSelected: ((String) -> Void)? = nil,
                onWindowDidBecomeKey: (() -> Void)? = nil,
                onWindowDidResignKey: (() -> Void)? = nil,
                onWindowWillClose: (() -> Void)? = nil) {
        self.title = title
        self.sizing = sizing
        self.tabs = tabs
        self.defaultTabID = defaultTabID
        self.edgePadding = edgePadding
        self.tabBar = tabBar
        self.styleMask = styleMask
        self.placement = placement
        self.usesFocusSink = usesFocusSink
        self.installsTemporaryMainMenu = installsTemporaryMainMenu
        self.aboutMenuAction = aboutMenuAction
        self.onWindowDidBuild = onWindowDidBuild
        self.onTabSelected = onTabSelected
        self.onWindowDidBecomeKey = onWindowDidBecomeKey
        self.onWindowDidResignKey = onWindowDidResignKey
        self.onWindowWillClose = onWindowWillClose
    }

    /// The original shape: a stated content size. Equivalent to `sizing: .fixed(_:)`.
    public init(title: String,
                contentSize: NSSize,
                tabs: [SettingsTabSpec],
                defaultTabID: String? = nil,
                edgePadding: CGFloat = SettingsWindowConfiguration.defaultEdgePadding,
                tabBar: TabBar = .toolbar,
                styleMask: NSWindow.StyleMask = [.titled, .closable],
                placement: Placement = .raised,
                usesFocusSink: Bool = true,
                installsTemporaryMainMenu: Bool = false,
                aboutMenuAction: Selector? = nil,
                onWindowDidBuild: ((NSWindow) -> Void)? = nil,
                onTabSelected: ((String) -> Void)? = nil,
                onWindowDidBecomeKey: (() -> Void)? = nil,
                onWindowDidResignKey: (() -> Void)? = nil,
                onWindowWillClose: (() -> Void)? = nil) {
        self.init(title: title,
                  sizing: .fixed(contentSize),
                  tabs: tabs,
                  defaultTabID: defaultTabID,
                  edgePadding: edgePadding,
                  tabBar: tabBar,
                  styleMask: styleMask,
                  placement: placement,
                  usesFocusSink: usesFocusSink,
                  installsTemporaryMainMenu: installsTemporaryMainMenu,
                  aboutMenuAction: aboutMenuAction,
                  onWindowDidBuild: onWindowDidBuild,
                  onTabSelected: onTabSelected,
                  onWindowDidBecomeKey: onWindowDidBecomeKey,
                  onWindowDidResignKey: onWindowDidResignKey,
                  onWindowWillClose: onWindowWillClose)
    }
}

// MARK: - Tab View Controller

/// An `NSTabViewController` that re-seats keyboard focus on the focus sink whenever the
/// selected tab changes, and reports selection changes upward.
///
/// The delegate method is OVERRIDDEN rather than a second delegate installed:
/// `NSTabViewController` is its own tabView's delegate and traps if that is reassigned.
/// The async hop is required — at `didSelect` the newly selected tab's view is not yet in
/// the window, so `makeFirstResponder` would be sent to nil.
@MainActor
private final class SettingsTabViewController: NSTabViewController {
    var usesFocusSink = true
    var onSelect: ((Int) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        onSelect?(selectedTabViewItemIndex)

        guard usesFocusSink, let contentView = tabViewItem?.view else { return }
        Task { @MainActor [weak self] in
            guard self != nil,
                  let button = Self.findSinkButton(in: contentView),
                  let window = unsafe button.window else { return }
            window.makeFirstResponder(button)
        }
    }

    private static func findSinkButton(in view: NSView) -> SettingsFocusSink.SinkButton? {
        if let button = view as? SettingsFocusSink.SinkButton { return button }
        for subview in view.subviews {
            if let found = findSinkButton(in: subview) { return found }
        }
        return nil
    }
}

// MARK: - Settings Window Controller

/// Owns the one Settings window: builds it on first open, reuses it while it is up, and
/// discards it in `windowWillClose`. Nothing from a previous opening survives, which is
/// deliberate — transient per-tab state resets rather than persisting invisibly.
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate, Loggable {
    public nonisolated static let logTag = "[SettingsWindow]"

    private let configuration: SettingsWindowConfiguration

    private var window: NSWindow?
    private var tabViewController: SettingsTabViewController?
    private var tabIDs: [String] = []

    /// The content size the current window was built with — `configuration.sizing`
    /// resolved against the tabs' measured content. Meaningful only while `window` is.
    private var contentSize: NSSize = .zero

    /// The last tab id handed to `onTabSelected`, so the explicit report after building
    /// cannot double-fire with AppKit's own `didSelect` callback.
    private var lastReportedTabID: String?

    /// Saved main menu, restored on close when `installsTemporaryMainMenu` is on.
    private var savedMainMenu: NSMenu?
    private var temporaryMainMenuInstalled = false

    public init(_ configuration: SettingsWindowConfiguration) {
        self.configuration = configuration
        super.init()
    }

    // MARK: Public API

    /// The window, if one is currently up and visible — for a caller that must know
    /// whether Settings is open before, say, changing activation policy.
    public var visibleWindow: NSWindow? {
        guard let window, window.isVisible else { return nil }
        return window
    }

    /// The id of the currently selected tab, or nil when the window is not built.
    public var selectedTabID: String? {
        guard let index = tabViewController?.selectedTabViewItemIndex,
              tabIDs.indices.contains(index) else { return nil }
        return tabIDs[index]
    }

    /// Opens the window, raising an already-open one rather than building a second, and
    /// selecting `tab` if one is named.
    public func open(tab id: String? = nil) {
        let target = id ?? configuration.defaultTabID ?? configuration.tabs.first?.id

        if let existing = window, existing.isVisible {
            if let target { selectTab(target) }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            log("Settings window already open; switched to tab '\(target ?? "—")'.")
            return
        }

        buildWindow()
        if let target { selectTab(target) }

        guard let window else { return }
        if let target { reportTabSelected(target) }
        installTemporaryMainMenuIfNeeded()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        log("Settings window opened on tab '\(target ?? "—")'.")
    }

    /// Selects a tab by id. A no-op when the window is not built or the id is unknown —
    /// what a stale menu item should do rather than crash.
    public func selectTab(_ id: String) {
        guard let tabViewController, let index = tabIDs.firstIndex(of: id) else { return }
        tabViewController.selectedTabViewItemIndex = index
    }

    /// Delivers `onTabSelected` at most once per actual change.
    ///
    /// AppKit does not reliably call `tabView(_:didSelect:)` for a tab view's initial
    /// selection, and assigning `selectedTabViewItemIndex` the index it already holds
    /// produces no callback at all — so without the explicit report after building, per-tab
    /// setup would not run until the user left the opening tab and came back.
    private func reportTabSelected(_ id: String) {
        guard lastReportedTabID != id else { return }
        lastReportedTabID = id
        configuration.onTabSelected?(id)
    }

    /// Closes the window if it is open. Teardown runs through `windowWillClose`.
    public func close() {
        window?.performClose(nil)
    }

    // MARK: Building

    private func buildWindow() {
        guard window == nil else { return }
        guard !configuration.tabs.isEmpty else {
            log("ERROR: Settings window has no tabs; refusing to build.")
            return
        }

        /// The tabs' controllers are built BEFORE the window, because under `.fitToContent`
        /// the window's size is theirs to decide.
        tabIDs = configuration.tabs.map(\.id)
        let controllers = configuration.tabs.map {
            $0.makeViewController(configuration.usesFocusSink)
        }
        let contentSize = resolveContentSize(measuring: controllers)
        self.contentSize = contentSize

        /// `NSWindow(contentRect:)` takes a CONTENT rect and derives the frame itself.
        /// Passing `NSWindow.frameRect(forContentRect:styleMask:)` here would add the
        /// titlebar height a second time.
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize),
                              styleMask: configuration.styleMask,
                              backing: .buffered,
                              defer: false)
        window.title = configuration.title
        window.contentMinSize = contentSize
        window.contentMaxSize = contentSize
        /// AppKit's default of `true` performs an extra release on close, over-releasing a
        /// window this controller holds strongly.
        window.isReleasedWhenClosed = false
        window.delegate = self

        switch configuration.tabBar {
        case .toolbar:
            window.contentViewController = buildTabViewController(hosting: controllers)
        case .hidden:
            window.contentViewController = buildSingleTabController(hosting: controllers)
        }

        window.setContentSize(contentSize)
        place(window)
        self.window = window

        configuration.onWindowDidBuild?(window)
    }

    /// `configuration.sizing` as a concrete size. `.fixed` is returned as is; the
    /// measuring `.fitToContent` does happens here, once, against the built controllers.
    private func resolveContentSize(measuring controllers: [NSViewController]) -> NSSize {
        switch configuration.sizing {
        case .fixed(let size):
            return size
        case .fitToContent(let width, let minimumHeight):
            let tallest = controllers
                .map { Self.fittingHeight(of: $0, width: width) }
                .max() ?? 0
            return NSSize(width: width, height: max(tallest, minimumHeight))
        }
    }

    /// The height `controller`'s view wants at `width`, captions wrapped at that width.
    ///
    /// A hosting controller is asked through SwiftUI's own layout (`sizeThatFits`), which
    /// needs no window: proposing a token height to a top-aligned, free-to-grow tab yields
    /// the content's ideal height. An AppKit controller is asked through Auto Layout, its
    /// width pinned for the duration of the question. Rounded up: a fractional content
    /// height would put the window on a half-point boundary and blur every hairline in it.
    private static func fittingHeight(of controller: NSViewController, width: CGFloat) -> CGFloat {
        if let hosting = controller as? (any SettingsHostingControllerSizing) {
            return ceil(hosting.fittingHeight(forWidth: width))
        }
        let view = controller.view
        let widthConstraint = view.widthAnchor.constraint(equalToConstant: width)
        widthConstraint.isActive = true
        defer { widthConstraint.isActive = false }
        return ceil(view.fittingSize.height)
    }

    private func buildTabViewController(hosting controllers: [NSViewController])
    -> NSTabViewController {
        let tabViewController = SettingsTabViewController()
        tabViewController.tabStyle = .toolbar
        tabViewController.usesFocusSink = configuration.usesFocusSink
        tabViewController.onSelect = { [weak self] index in
            guard let self, self.tabIDs.indices.contains(index) else { return }
            self.reportTabSelected(self.tabIDs[index])
        }

        for (spec, controller) in zip(configuration.tabs, controllers) {
            pinToContentSize(controller.view)

            let item = NSTabViewItem(viewController: controller)
            item.label = spec.title
            if let symbolName = spec.symbolName {
                item.image = NSImage(systemSymbolName: symbolName,
                                     accessibilityDescription: spec.title)
            }
            tabViewController.addTabViewItem(item)
        }

        tabViewController.view.layoutSubtreeIfNeeded()
        self.tabViewController = tabViewController
        return tabViewController
    }

    private func buildSingleTabController(hosting controllers: [NSViewController])
    -> NSViewController {
        guard let controller = controllers.first else { return NSViewController() }

        /// With no tab view controller to measure it, the hosted view must NOT size the
        /// window: `NSHostingView` answers a size change by resizing the window, which
        /// resizes it again, until AppKit throws `NSGenericException`. `sizingOptions = []`
        /// switches that propagation off and the window's fixed min/max size decides.
        if let hosting = controller as? (any SettingsHostingControllerSizing) {
            hosting.disableAutomaticSizing()
        }
        /// `NSHostingView` opts out of the autoresizing mask, so with sizing off it
        /// collapses to zero. Handing the mask back makes the view one the window TELLS its
        /// size, which cannot answer back — hence no constraint loop.
        controller.view.translatesAutoresizingMaskIntoConstraints = true
        controller.view.frame = NSRect(origin: .zero, size: contentSize)
        controller.view.autoresizingMask = [.width, .height]
        return controller
    }

    /// Pins a tab's view to the content size, so `NSTabViewController` measures every tab
    /// the same and the window does not resize between them.
    private func pinToContentSize(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: contentSize.width),
            view.heightAnchor.constraint(equalToConstant: contentSize.height),
        ])
    }

    private func place(_ window: NSWindow) {
        switch configuration.placement {
        case .centered:
            window.center()
        case .raised:
            guard let visibleFrame = NSScreen.main?.visibleFrame else {
                window.center()
                return
            }
            let frame = window.frame
            let origin = NSPoint(x: visibleFrame.midX - frame.width / 2.0,
                                 y: visibleFrame.midY - frame.height / 12.0)
            window.setFrameOrigin(origin)
        case .none:
            break
        }
    }

    // MARK: Temporary Main Menu

    private func installTemporaryMainMenuIfNeeded() {
        guard configuration.installsTemporaryMainMenu, !temporaryMainMenuInstalled else {
            return
        }
        savedMainMenu = NSApp.mainMenu
        NSApp.mainMenu = SettingsMainMenu.make(aboutAction: configuration.aboutMenuAction)
        temporaryMainMenuInstalled = true
    }

    private func restoreMainMenuIfNeeded() {
        guard temporaryMainMenuInstalled else { return }
        NSApp.mainMenu = savedMainMenu
        savedMainMenu = nil
        temporaryMainMenuInstalled = false
    }

    // MARK: NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        configuration.onWindowDidBecomeKey?()
    }

    public func windowDidResignKey(_ notification: Notification) {
        configuration.onWindowDidResignKey?()
    }

    public func windowWillClose(_ notification: Notification) {
        configuration.onWindowWillClose?()

        /// Dropped before the view tree goes away, so AppKit is not left holding a
        /// responder inside a controller about to be deallocated.
        window?.makeFirstResponder(nil)
        restoreMainMenuIfNeeded()

        window?.contentViewController = nil
        tabViewController = nil
        tabIDs = []
        lastReportedTabID = nil
        window = nil
        log("Settings window closed.")
    }
}

// MARK: - Hosting Controller Sizing

/// Lets the controller talk to a hosting controller about size without knowing its
/// generic parameter: switching off automatic size propagation
/// (`buildSingleTabController`) and measuring its content (`.fitToContent`).
@MainActor
public protocol SettingsHostingControllerSizing: AnyObject {
    func disableAutomaticSizing()
    /// The height the hosted view wants at `width`.
    func fittingHeight(forWidth width: CGFloat) -> CGFloat
}

extension NSHostingController: SettingsHostingControllerSizing {
    public func disableAutomaticSizing() { sizingOptions = [] }

    /// Height 1, not 0: a zero proposal is the one some SwiftUI containers treat as
    /// "collapse", while any positive token is simply too small and answered with the
    /// content's ideal height.
    public func fittingHeight(forWidth width: CGFloat) -> CGFloat {
        sizeThatFits(in: NSSize(width: width, height: 1)).height
    }
}



/// ─────────────────────────────────────────────────────────────────────────────────────
/// REUSABLE SETTINGS CONTENT
///
/// Each of these is independent of `SettingsWindowController` and of the others, and can be
/// dropped into a window a project builds itself.
/// ─────────────────────────────────────────────────────────────────────────────────────

// MARK: - Focus Sink

/// An invisible, zero-size focus trap that sits ahead of every real control in a Settings
/// tab.
///
/// AppKit assigns keyboard focus to the first focusable control when a window opens,
/// drawing a focus ring nobody asked for. The sink is first instead and absorbs that
/// assignment, drawing nothing — no focus ring, no size.
///
/// A SINK, not a suppression: focus is real, one Tab press behind the first control, so
/// keyboard users get the ring on their first Tab and mouse users never see one.
///
/// Return and Space are swallowed so the sink cannot be "pressed"; every other key, Tab
/// included, drives the key-view loop normally.
@MainActor
public struct SettingsFocusSink: NSViewRepresentable {

    public init() {}

    public func makeNSView(context: Context) -> SinkButton {
        let button = SinkButton()
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.title = ""
        button.focusRingType = .none
        button.translatesAutoresizingMaskIntoConstraints = false
        /// Zero-size at required priority, so the button contributes no intrinsic size to
        /// the hosting view that wraps it.
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 0),
            button.heightAnchor.constraint(equalToConstant: 0),
        ])
        /// The async hop is needed: at `makeNSView` return the hosting view is not yet in a
        /// window, so `window?.makeFirstResponder` would be sent to nil.
        ///
        /// The visibility check matters in a tabbed window: every tab's view is built up
        /// front to be measured, so every tab's sink runs this and the last one would claim
        /// focus — possibly inside a tab the user cannot see. A sink that declines here gets
        /// its turn when `SettingsTabViewController` re-seats focus on its tab.
        Task { @MainActor [weak button] in
            guard let button, let window = unsafe button.window,
                  !button.isHiddenOrHasHiddenAncestor else { return }
            window.makeFirstResponder(button)
        }
        return button
    }

    public func updateNSView(_ nsView: SinkButton, context: Context) {}

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: SinkButton,
                             context: Context) -> CGSize? {
        .zero
    }

    public final class SinkButton: NSButton {
        public override var acceptsFirstResponder: Bool { true }

        public override func keyDown(with event: NSEvent) {
            /// 36 = Return, 49 = Space. Discarded outright: no action, no beep.
            if event.keyCode == 36 || event.keyCode == 49 { return }
            super.keyDown(with: event)
        }

        /// The sink is invisible and zero-sized, so it cannot be clicked — but nothing
        /// should happen if it somehow is.
        public override func performClick(_ sender: Any?) {}
    }
}

/// Places `SettingsFocusSink` ahead of the wrapped content, collapsed to nothing.
/// `isActive: false` passes the content straight through.
@MainActor
public struct SettingsFocusSinkWrapper<Content: View>: View {
    private let isActive: Bool
    private let content: () -> Content

    public init(isActive: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.isActive = isActive
        self.content = content
    }

    public var body: some View {
        if isActive {
            VStack(spacing: 0) {
                /// Zero height at the SwiftUI level as well as at the Auto Layout level;
                /// the wrapped content's own layout is untouched.
                SettingsFocusSink()
                    .frame(height: 0)
                    .clipped()
                    .accessibilityHidden(true)

                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Temporary Main Menu

/// Builds the minimal main menu a menu-bar-only (`LSUIElement`) app installs while its
/// Settings window is open.
///
/// Such an app has no menu bar of its own, so without this the Settings window gets no
/// Cut/Copy/Paste, no ⌘W and no ⌘Q. `SettingsWindowController` installs this when
/// `installsTemporaryMainMenu` is on and restores the original menu on close.
@MainActor
public enum SettingsMainMenu {

    /// `aboutAction` targets `NSApp.delegate`, for an app that routes About somewhere of
    /// its own; nil leaves AppKit's standard About panel.
    public static func make(aboutAction: Selector? = nil) -> NSMenu {
        let mainMenu = NSMenu()
        let appName = ProcessInfo.processInfo.processName

        /// ----- Application menu (first) -----
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appSubmenu = NSMenu()

        if let aboutAction {
            let aboutItem = NSMenuItem(title: "About \(appName)",
                                       action: aboutAction, keyEquivalent: "?")
            aboutItem.target = NSApp.delegate
            appSubmenu.addItem(aboutItem)
        } else {
            appSubmenu.addItem(withTitle: "About \(appName)",
                               action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                               keyEquivalent: "")
        }

        appSubmenu.addItem(.separator())
        appSubmenu.addItem(withTitle: "Hide \(appName)",
                           action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appSubmenu.addItem(
            withTitle: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appSubmenu.addItem(withTitle: "Show All",
                           action: #selector(NSApplication.unhideAllApplications(_:)),
                           keyEquivalent: "")

        appSubmenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit \(appName)",
                                  action: #selector(NSApplication.terminate(_:)),
                                  keyEquivalent: "q")
        quitItem.target = NSApp
        appSubmenu.addItem(quitItem)
        appMenuItem.submenu = appSubmenu

        /// ----- File -----
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        let closeItem = NSMenuItem(title: "Close",
                                   action: #selector(NSWindow.performClose(_:)),
                                   keyEquivalent: "w")
        closeItem.target = nil /// Let the responder chain handle close.
        fileMenu.addItem(closeItem)
        fileMenuItem.submenu = fileMenu

        /// ----- Edit -----
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        editMenuItem.submenu = CleanEditMenu(title: "Edit")

        /// ----- Window -----
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize",
                                      action: #selector(NSWindow.performMiniaturize(_:)),
                                      keyEquivalent: "m"))
        windowMenuItem.submenu = windowMenu

        return mainMenu
    }

    /// Populates an Edit-style menu with only the intended actions, wired to the responder
    /// chain.
    ///
    /// `nonisolated` so `CleanEditMenu`'s nonisolated inits can call it without sending
    /// `self` across an isolation boundary. Safe because it touches only the menu passed
    /// in; the `dispatchPrecondition` asserts the main-thread invariant AppKit already
    /// guarantees for menu inits and `menuNeedsUpdate`.
    public nonisolated static func populateEditMenu(_ menu: NSMenu) {
        dispatchPrecondition(condition: .onQueue(.main))
        menu.removeAllItems()
        menu.addItem(NSMenuItem(title: "Undo",
                                action: #selector(WindowKitUndoActions.undo(_:)), keyEquivalent: "z"))
        menu.addItem(NSMenuItem(title: "Redo",
                                action: #selector(WindowKitUndoActions.redo(_:)), keyEquivalent: "Z"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Cut",
                                action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        menu.addItem(NSMenuItem(title: "Copy",
                                action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: "Paste",
                                action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        menu.addItem(NSMenuItem(title: "Select All",
                                action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
    }
}

/// An `NSMenu` that repopulates itself on every update, so AppKit cannot persistently
/// inject items (Start Dictation, Emoji & Symbols) into the Edit menu.
///
/// The inits are unannotated because an override cannot be more isolated than what it
/// overrides and NSMenu's bridged inits are nonisolated — which is why `populateEditMenu`
/// is nonisolated too.
public final class CleanEditMenu: NSMenu, NSMenuDelegate {
    public override init(title: String) {
        super.init(title: title)
        self.delegate = self
        SettingsMainMenu.populateEditMenu(self)
    }

    public required init(coder: NSCoder) {
        super.init(coder: coder)
        self.delegate = self
        SettingsMainMenu.populateEditMenu(self)
    }

    @MainActor
    public func menuNeedsUpdate(_ menu: NSMenu) {
        SettingsMainMenu.populateEditMenu(menu)
    }
}

// MARK: - Undo Actions

/// Declares the responder-chain actions `undo:` and `redo:` so the Edit menu can name them
/// with `#selector`, which the compiler checks, instead of building a `Selector` from a
/// string. AppKit implements them (on NSResponder subclasses and the window's undo
/// manager) without exposing them to Swift. Never instantiated; it only spells
/// the selectors.
private final class WindowKitUndoActions: NSObject {
    @objc func undo(_ sender: Any?) {}
    @objc func redo(_ sender: Any?) {}
}

// MARK: - ━━━━━━━━━━ 2. MainWindowLifetime ━━━━━━━━━━

/// Quits a single-main-window app when that window closes, even while the settings window
/// is still open.
///
/// `applicationShouldTerminateAfterLastWindowClosed` returning `true` is not enough once a
/// `SettingsWindowController` window exists: it is an AppKit window outside SwiftUI's scene
/// graph, so closing the main window with Settings open leaves the app running on the
/// settings window alone — and clicking the Dock icon does NOT bring a SwiftUI
/// `WindowGroup` window back in that state, stranding the user with no way to reopen it.
/// Tying the app's lifetime to the main window removes that state: closing it quits, and
/// the settings window goes with it.
///
/// Call once the main window exists — from a window-accessor view, or wherever the app
/// first gets hold of its `NSWindow`:
///
///     MainWindowLifetime.terminateWhenClosed(window)
///
/// Repeat calls for the same window are ignored, so it is safe from an `onChange` that
/// fires more than once. Not for apps that keep running without a window (menu-bar
/// applets) or that manage several document windows.
@MainActor
public enum MainWindowLifetime: Loggable {
    public nonisolated static let logTag = "[MainWindowLifetime]"

    private static var observers: [ObjectIdentifier: CloseObserver] = [:]

    /// Terminate the app when `window` closes.
    public static func terminateWhenClosed(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard observers[id] == nil else { return }
        observers[id] = CloseObserver(window: window)
        log("Watching \"\(window.title)\" — closing it quits the app.")
    }

    /// Undo `terminateWhenClosed(_:)` for `window` (for example before replacing it).
    public static func stopTerminatingWhenClosed(_ window: NSWindow) {
        observers[ObjectIdentifier(window)] = nil
    }

    /// Selector-based on purpose: the block-based observer API needs an `@Sendable`
    /// closure and a token that a nonisolated `deinit` cannot safely remove. AppKit posts
    /// `willCloseNotification` on the main thread.
    @MainActor
    private final class CloseObserver: NSObject {
        init(window: NSWindow) {
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillClose(_:)),
                name: NSWindow.willCloseNotification, object: window)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            MainWindowLifetime.log("Main window closing — terminating.")
            NSApp.terminate(nil)
        }
    }
}

// MARK: - ━━━━━━━━━━ 3. OpenPanel ━━━━━━━━━━
///
///   let selection = await OpenPanelPresenter.present(
///       configuration: .init(canChooseDirectories: true, prompt: "Choose"),
///       attachedTo: window)                                // nil → key, then main window
///   guard case .urls(let urls) = selection else { return }
///
/// Project-wide panel defaults (initial folder, size, resizability, movability) live on
/// `OpenPanelPresenter.defaults`; set them once at launch if they differ from the
/// defaults (Desktop, 600 × 400, fixed, immovable):
///
///   OpenPanelPresenter.defaults.directory = .applications  // to browse for app bundles
///
/// Generic, reusable NSOpenPanel helper: presents the panel as a sheet on the asking window
/// and returns the person's choice through `async`, so a call site is one `await` instead
/// of a completion handler and a hand-configured panel.
///
/// App-wide defaults live on `OpenPanelPresenter.defaults`, with per-call overrides for the
/// initial folder, the size, resizability and movability. `canCreateDirectories` and
/// `delegate` are left out of the panel unless given.

/// App-wide defaults for every panel `OpenPanelPresenter` shows. Set once, at launch,
/// through `OpenPanelPresenter.defaults`, only where they differ from these.
@MainActor
struct OpenPanelDefaults {
    /// Where a panel opens when its configuration names no `directoryURL`.
    enum Directory {
        /// `~/Desktop`. The default.
        case desktop
        /// `/Applications`, for browsing app bundles.
        case applications
        /// The home folder.
        case home
        /// A fixed folder.
        case url(URL)
        /// Leaves `directoryURL` unset, so AppKit opens wherever the last panel left off.
        case system

        var url: URL? {
            switch self {
            case .desktop:
                FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            case .applications:
                URL(fileURLWithPath: "/Applications", isDirectory: true)
            case .home:
                FileManager.default.homeDirectoryForCurrentUser
            case .url(let url):
                url
            case .system:
                nil
            }
        }
    }

    var directory: Directory = .desktop
    /// Applied with `setContentSize` before the sheet is shown.
    var contentSize = NSSize(width: 600, height: 400)
    /// `false` removes `.resizable` from the panel's style mask.
    var isResizable = false
    var isMovable = false
}

@MainActor
struct OpenPanelConfiguration {
    var canChooseFiles: Bool = true
    var canChooseDirectories: Bool = false
    var allowsMultipleSelection: Bool = false
    var allowedContentTypes: [UTType] = []
    /// Lets the person open packages such as app bundles and pick something inside them.
    var treatsFilePackagesAsDirectories: Bool = false

    var title: String?
    var message: String?
    var prompt: String?

    /// Optional initial directory. If `nil`, `OpenPanelPresenter.defaults.directory`
    /// decides (the Desktop, unless the project changed it).
    var directoryURL: URL?

    /// Per-panel overrides of `OpenPanelPresenter.defaults`. `nil` takes the default.
    var contentSize: NSSize?
    var isResizable: Bool?
    var isMovable: Bool?

    /// Whether the panel offers New Folder. `nil` keeps AppKit's default.
    var canCreateDirectories: Bool?
    /// Filters and validates what can be chosen, e.g. to allow only one kind of package. The
    /// panel holds its delegate weakly; the presenter keeps this one alive until it closes.
    var delegate: (any NSOpenSavePanelDelegate)?

    init(
        canChooseFiles: Bool = true,
        canChooseDirectories: Bool = false,
        allowsMultipleSelection: Bool = false,
        allowedContentTypes: [UTType] = [],
        treatsFilePackagesAsDirectories: Bool = false,
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        directoryURL: URL? = nil,
        contentSize: NSSize? = nil,
        isResizable: Bool? = nil,
        isMovable: Bool? = nil,
        canCreateDirectories: Bool? = nil,
        delegate: (any NSOpenSavePanelDelegate)? = nil) {
        self.canChooseFiles = canChooseFiles
        self.canChooseDirectories = canChooseDirectories
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowedContentTypes = allowedContentTypes
        self.treatsFilePackagesAsDirectories = treatsFilePackagesAsDirectories
        self.title = title
        self.message = message
        self.prompt = prompt
        self.directoryURL = directoryURL
        self.contentSize = contentSize
        self.isResizable = isResizable
        self.isMovable = isMovable
        self.canCreateDirectories = canCreateDirectories
        self.delegate = delegate }
}

@MainActor
enum OpenPanelSelection { case canceled; case urls([URL]) }

/// Centralized helper for presenting NSOpenPanel as a sheet with consistent sizing.
@MainActor
enum OpenPanelPresenter {
    /// Applied to every panel; each value can be overridden per panel on its configuration.
    static var defaults = OpenPanelDefaults()

    /// Presents an NSOpenPanel configured with the provided options.
    /// - Parameters:
    ///   - configuration: Configuration options for the panel.
    ///   - window: The window to attach the sheet to. If nil, uses keyWindow or mainWindow.
    /// - Returns: '.urls([URL])' if the user confirmed, '.canceled' otherwise.
    static func present(
        configuration: OpenPanelConfiguration,
        attachedTo window: NSWindow? = nil
    ) async -> OpenPanelSelection {
        let panel = NSOpenPanel()

        /// Core configuration.
        panel.canChooseFiles = configuration.canChooseFiles
        panel.canChooseDirectories = configuration.canChooseDirectories
        panel.allowsMultipleSelection = configuration.allowsMultipleSelection
        panel.treatsFilePackagesAsDirectories = configuration.treatsFilePackagesAsDirectories

        if !configuration.allowedContentTypes.isEmpty {
            panel.allowedContentTypes = configuration.allowedContentTypes }

        /// The configuration's folder, else the project default (~/Desktop unless changed).
        if let directoryURL = configuration.directoryURL ?? defaults.directory.url {
            panel.directoryURL = directoryURL }

        if let title = configuration.title { panel.title = title }
        if let message = configuration.message { panel.message = message }
        if let prompt = configuration.prompt { panel.prompt = prompt }
        if let canCreate = configuration.canCreateDirectories { panel.canCreateDirectories = canCreate }
        panel.delegate = configuration.delegate

        /// Fixed size and non-resizable, immovable behavior unless the project or this
        /// panel says otherwise.
        if !(configuration.isResizable ?? defaults.isResizable) {
            panel.styleMask.remove(.resizable) }
        panel.setContentSize(configuration.contentSize ?? defaults.contentSize)
        panel.isMovable = configuration.isMovable ?? defaults.isMovable

        let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow

        /// `panel.delegate` is weak; this reference holds the delegate until the panel closes.
        let delegate = configuration.delegate
        defer { withExtendedLifetime(delegate) {} }

        return await withCheckedContinuation { continuation in
            if let targetWindow {
                /// Present as sheet attached to the specified window
                panel.beginSheetModal(for: targetWindow) { response in
                    if response == .OK { continuation.resume(returning: .urls(panel.urls))
                    } else { continuation.resume(returning: .canceled) } }
            } else {
                /// Fallback: a standalone modeless panel, for when no window is available
                /// to attach a sheet to (should rarely happen). `begin` does not block the
                /// rest of the app.
                panel.begin { response in
                    if response == .OK { continuation.resume(returning: .urls(panel.urls))
                    } else { continuation.resume(returning: .canceled) } }
            }
        }
    }
}

// MARK: - ━━━━━━━━━━ 4. AboutPanel ━━━━━━━━━━
///
/// From the About menu item's action:
///
///   AppInfoCommands(appName: "MyApp") { AboutPanel.show() }  // MenuKit's About item

/// The standard About panel, with its credits built from the bundled `Credits.html` without
/// WebKit.
///
/// Left to find `Credits.html` itself, AppKit reads it with its HTML import, which runs
/// WebKit synchronously on the main thread: when WebKit starts cold, the app hangs for
/// seconds before the panel appears. Built here instead, the panel opens at once.
///
/// The credits file is simple by design — paragraphs, line breaks, links, bold, and
/// character references, in the system font at the size its CSS sets — and is set in that style: the
/// `font-size` and `line-height` of its `body` rule (10 pt and 1.1 when absent), a gap of
/// one font size between paragraphs, whitespace collapsed as HTML collapses it, links
/// clickable, and the text color following light and dark. A blank line is kept above the
/// first paragraph and below the last, as AppKit's own reading gave the panel. Anything the
/// file holds beyond that (other tags, `<style>`, comments) is passed over, never shown.
///
/// With no `Credits.html` in the bundle, the panel is shown as AppKit would show it.
@MainActor
enum AboutPanel {

    /// Opens the panel, as `orderFrontStandardAboutPanel(_:)` would.
    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: credits.map { [.credits: $0] } ?? [:])
    }

    /// Built once, on first use: the file does not change while the app runs.
    private static let credits: NSAttributedString? = {
        guard let url = Bundle.main.url(forResource: "Credits", withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return credits(fromHTML: html)
    }()

    /// The credits for `html`. Exposed for checking a credits file outside the panel.
    static func credits(fromHTML html: String) -> NSAttributedString {
        let fontSize = cssNumber("font-size", in: html) ?? 10
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = cssNumber("line-height", in: html) ?? 1.1
        style.paragraphSpacing = fontSize
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ]

        var paragraphs: [NSMutableAttributedString] = []
        var current = NSMutableAttributedString()
        var link: URL?
        var boldDepth = 0
        var atLineStart = true

        func trimTrailingSpaces() {
            while current.string.hasSuffix(" ") {
                current.deleteCharacters(in: NSRange(location: current.length - 1, length: 1))
            }
        }
        func endParagraph() {
            trimTrailingSpaces()
            // An empty paragraph takes no room, as in a browser.
            if current.length > 0 { paragraphs.append(current) }
            current = NSMutableAttributedString()
            atLineStart = true
        }

        for token in tokens(inBodyOf: html) {
            switch token {
            case .open("p"), .close("p"):
                endParagraph()
            case .open("br"):
                trimTrailingSpaces()
                current.append(NSAttributedString(string: "\u{2028}", attributes: base))
                atLineStart = true
            case .link(let href):
                link = href.flatMap { URL(string: $0) }
            case .close("a"):
                link = nil
            case .open("b"), .open("strong"):
                boldDepth += 1
            case .close("b"), .close("strong"):
                boldDepth = max(boldDepth - 1, 0)
            case .text(let text):
                var collapsed = String()
                for character in text {
                    if character.isWhitespace && character != "\u{00A0}" {
                        if !atLineStart, collapsed.last != " ",
                           !(collapsed.isEmpty && current.string.hasSuffix(" ")) {
                            collapsed.append(" ")
                        }
                    } else {
                        collapsed.append(character)
                        atLineStart = false
                    }
                }
                guard !collapsed.isEmpty else { continue }
                var attributes = base
                if let link { attributes[.link] = link }
                if boldDepth > 0 { attributes[.font] = NSFont.boldSystemFont(ofSize: fontSize) }
                current.append(NSAttributedString(string: collapsed, attributes: attributes))
            default:
                break
            }
        }
        endParagraph()

        // The leading newline is the blank line above. Each paragraph ends in one, and the
        // empty line a text view shows after a final newline is the blank line beneath.
        let result = NSMutableAttributedString(string: "\n", attributes: base)
        for paragraph in paragraphs {
            result.append(paragraph)
            result.append(NSAttributedString(string: "\n", attributes: base))
        }
        return result
    }

    // MARK: Reading the HTML

    private enum Token: Equatable {
        case open(String)
        case close(String)
        /// `<a>`, with its `href`.
        case link(String?)
        case text(String)
    }

    /// The tags and text between `<body>` and `</body>` (or the whole file, without them).
    /// Comments, doctypes, and the contents of `<style>` and `<script>` are dropped.
    private static func tokens(inBodyOf html: String) -> [Token] {
        var tokens: [Token] = []
        var rest = Substring(html)
        if let body = rest.range(of: "<body", options: .caseInsensitive),
           let open = rest[body.upperBound...].firstIndex(of: ">") {
            rest = rest[rest.index(after: open)...]
            if let end = rest.range(of: "</body", options: .caseInsensitive) { rest = rest[..<end.lowerBound] }
        }
        while !rest.isEmpty {
            guard let lessThan = rest.firstIndex(of: "<") else {
                tokens.append(.text(decodingReferences(String(rest))))
                break
            }
            if lessThan > rest.startIndex {
                tokens.append(.text(decodingReferences(String(rest[..<lessThan]))))
            }
            rest = rest[lessThan...]
            if rest.hasPrefix("<!--") {
                rest = rest.range(of: "-->").map { rest[$0.upperBound...] } ?? ""
                continue
            }
            guard let greaterThan = rest.firstIndex(of: ">") else {
                tokens.append(.text(decodingReferences(String(rest))))
                break
            }
            let inside = rest[rest.index(after: rest.startIndex)..<greaterThan]
            rest = rest[rest.index(after: greaterThan)...]
            let isClose = inside.hasPrefix("/")
            let name = (isClose ? inside.dropFirst() : inside)
                .prefix { $0.isLetter || $0.isNumber }.lowercased()
            guard !name.isEmpty else { continue }   // "<!DOCTYPE", "<?…?>"
            if !isClose, name == "style" || name == "script" {
                rest = rest.range(of: "</\(name)", options: .caseInsensitive).map { rest[$0.lowerBound...] } ?? ""
                continue
            }
            if isClose {
                tokens.append(.close(name))
            } else if name == "a" {
                tokens.append(.link(attribute("href", in: inside).map(decodingReferences)))
            } else {
                tokens.append(.open(name))
            }
        }
        return tokens
    }

    /// The value of `name` in a tag's inside, quoted or not.
    private static func attribute(_ name: String, in tag: Substring) -> String? {
        guard let match = tag.range(of: #"\b"# + name + #"\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#,
                                    options: [.regularExpression, .caseInsensitive]) else { return nil }
        var value = tag[match].drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces)
        if let first = value.first, first == "\"" || first == "'" { value = String(value.dropFirst().dropLast()) }
        return value
    }

    /// The number in the CSS declaration `property: <number>` (a "px" or "pt" unit is
    /// read as points), if the file's style has one.
    private static func cssNumber(_ property: String, in html: String) -> CGFloat? {
        guard let match = html.range(of: #"(?<![-\w])"# + property + #"\s*:\s*[0-9.]+"#,
                                     options: .regularExpression) else { return nil }
        return Double(html[match].drop { $0 != ":" }.dropFirst()
            .trimmingCharacters(in: .whitespaces)).map { CGFloat($0) }
    }

    private static let namedReferences: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·"
    ]

    /// `text` with `&name;`, `&#123;`, and `&#x1F600;` replaced; anything else left as is.
    private static func decodingReferences(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = String()
        var rest = Substring(text)
        while let ampersand = rest.firstIndex(of: "&") {
            out += rest[..<ampersand]
            let after = rest[rest.index(after: ampersand)...]
            guard let semicolon = after.prefix(12).firstIndex(of: ";") else {
                out.append("&"); rest = after; continue
            }
            let body = after[..<semicolon]
            let replacement: String?
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                replacement = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map(String.init)
            } else if body.hasPrefix("#") {
                replacement = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map(String.init)
            } else {
                replacement = namedReferences[String(body)]
            }
            if let replacement {
                out += replacement
                rest = after[after.index(after: semicolon)...]
            } else {
                out.append("&"); rest = after
            }
        }
        return out + rest
    }
}
