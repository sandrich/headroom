import AppKit
import SwiftUI
import ServiceManagement
import Sparkle

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = Store()
    private let sampler = SystemSampler()
    private let claudeClient = ClaudeLimitsClient()
    private let grokClient = GrokClient()
    private let codexClient = CodexClient()
    private let antigravityClient = AntigravityClient()
    private let bedrockClient = BedrockClient()
    private let ledger = Ledger()
    private let keepAwake = KeepAwake()

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var sampleTimer: Timer?
    private var timers: [Timer] = []
    private var tick = 0
    private var ledgerBusy = false
    private var claudeBackoffUntil = Date.distantPast
    private var antigravityBusy = false
    private var lastAntigravityFetch = Date.distantPast
    private var bedrockBusy = false
    private var currentInterval = 0.0
    private var showingNet = false
    private var snapshotDir: URL?
    private var hover: HoverController?
    private lazy var updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self)

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        Pricing.shared.load()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageOnly
            hover = HoverController(store: store, button: button)
        }
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if !UserDefaults.standard.bool(forKey: "didRegisterLoginItem") {
            UserDefaults.standard.set(true, forKey: "didRegisterLoginItem")
            try? SMAppService.mainApp.register()
        }

        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            snapshotDir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
        }

        showingNet = Prefs.bool(Prefs.showNet)
        startSampling()
        sample()
        // Establish the daily-totals baseline even when live network sampling is off.
        if !sampleNetworkLive { syncNetworkTotals() }
        refreshLimits(all: true)
        refreshUsage()
        refreshBedrock()
        if snapshotDir == nil { updater.startUpdater() }
        timers = [
            Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.refreshLimits()
                if !self.sampleNetworkLive { self.syncNetworkTotals() }
            },
            Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.refreshUsage() },
            // CloudWatch bills per metric requested, so poll gently (about $0.30 a month per region).
            Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in self?.refreshBedrock() },
        ]
        timers.forEach { $0.tolerance = 2 }
        if snapshotDir != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.writeSnapshots() }
        }

        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if Prefs.sampleInterval != currentInterval { startSampling() }
            let nowShowingNet = Prefs.bool(Prefs.showNet)
            if nowShowingNet && !showingNet && !popover.isShown {
                syncNetworkTotals()
            } else if !nowShowingNet && showingNet && !popover.isShown {
                store.net = nil
            }
            showingNet = nowShowingNet
            syncAwake()
            redraw()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if !self.sampleNetworkLive { self.syncNetworkTotals() }
            self.refreshLimits()
            self.refreshUsage()
            self.refreshBedrock()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ledger.flush()
        keepAwake.release()
    }

    // MARK: Sampling

    private func startSampling() {
        sampleTimer?.invalidate()
        currentInterval = Prefs.sampleInterval
        let t = Timer(timeInterval: currentInterval, repeats: true) { [weak self] _ in self?.sample() }
        t.tolerance = currentInterval * 0.1
        RunLoop.main.add(t, forMode: .common)
        sampleTimer = t
    }

    /// High-frequency network sampling only runs while the menu bar item or dashboard needs it.
    private var sampleNetworkLive: Bool {
        Prefs.bool(Prefs.showNet) || popover.isShown || snapshotDir != nil
    }

    private func sample() {
        let net = sampleNetworkLive ? sampler.network() : nil
        store.record(cpu: sampler.cpu(), gpu: sampler.gpu(), memory: sampler.memory(), network: net)
        // Battery changes slowly and reading the smart battery registry is the costliest probe.
        if tick % max(1, Int(5 / currentInterval)) == 0 { store.battery = sampler.battery() }
        // The interface name and address are only shown in the dashboard.
        if popover.isShown, tick % max(1, Int(10 / currentInterval)) == 0 { refreshNetInterface() }
        tick += 1
        syncAwake()
        redraw()
    }

    private func syncNetworkTotals() {
        let totals = sampler.syncNetworkTotals()
        if store.netTotals != totals { store.netTotals = totals }
    }

    private func refreshNetInterface() {
        let i = sampler.networkInterface()
        if store.netInterface != i { store.netInterface = i }
    }

    private func redraw() {
        guard let button = statusItem.button else { return }
        button.image = StatusRenderer.render(store, dark: button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)

    }

    private func checkForUpdates() {
        // An accessory app has to come forward, or Sparkle's window opens behind the frontmost app.
        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates(nil)
    }

    // MARK: Limits and usage

    /// Fetches only what is visible: strip items that are enabled, or everything while the popover is open.
    private func refreshLimits(force: Bool = false, all: Bool = false) {
        let all = all || force || popover.isShown
        if all || Prefs.bool(Prefs.showClaude), force || Date() >= claudeBackoffUntil {
            Task { @MainActor in
                do {
                    store.claudeLimits = try await claudeClient.fetch()
                    store.claudeError = nil
                    store.claudeAvailable = true
                } catch ClientError.notConfigured {
                    store.claudeAvailable = false
                    store.claudeLimits = nil
                    store.claudeError = nil
                } catch {
                    store.claudeAvailable = true
                    store.claudeError = error.localizedDescription
                    if case ClientError.http(429) = error { claudeBackoffUntil = Date().addingTimeInterval(300) }
                }
                // Extra logins are drawn only in the popover.
                guard all else { return redraw() }
                var extra: [ClaudeLimits] = []
                for client in ClaudeLimitsClient.extraAccounts() {
                    do {
                        extra.append(try await client.fetch())
                    } catch ClientError.notConfigured {
                    } catch ClientError.notLoggedIn {
                    } catch {
                        // Keep the last reading through a network or rate-limit hiccup.
                        if let old = store.claudeExtra.first(where: { $0.account == client.account }) { extra.append(old) }
                    }
                }
                store.claudeExtra = extra
                redraw()
            }
        }
        if all || Prefs.bool(Prefs.showGrok) { Task { @MainActor in
            do {
                store.grokPlan = try await grokClient.fetch()
                store.grokError = nil
                store.grokAvailable = true
            } catch ClientError.notConfigured {
                store.grokAvailable = false
                store.grokPlan = nil
            } catch {
                store.grokError = error.localizedDescription
            }
            redraw()
        } }
        if all || Prefs.bool(Prefs.showCodex) { Task { @MainActor in
            do {
                store.codexLimits = try await codexClient.fetch()
                store.codexError = nil
                store.codexAvailable = true
            } catch ClientError.notConfigured {
                store.codexAvailable = false
                store.codexLimits = nil
            } catch {
                store.codexAvailable = true
                store.codexError = error.localizedDescription
            }
            redraw()
        } }
        // `agy usage --json` spawns the CLI (~0.3s CPU), so poll every 3 min in the background and on open/force.
        let agyMinAge: TimeInterval = force ? 0 : (all ? 30 : 180)
        if all || Prefs.bool(Prefs.showAntigravity), !antigravityBusy,
           Date().timeIntervalSince(lastAntigravityFetch) >= agyMinAge {
            antigravityBusy = true
            Task { @MainActor in
                defer { antigravityBusy = false }
                do {
                    store.antigravityLimits = try await antigravityClient.fetch()
                    store.antigravityError = nil
                    store.antigravityAvailable = true
                    lastAntigravityFetch = Date()
                } catch ClientError.notConfigured {
                    store.antigravityAvailable = false
                    store.antigravityLimits = nil
                    store.antigravityError = nil
                    lastAntigravityFetch = Date()
                } catch {
                    if store.antigravityLimits != nil { store.antigravityError = error.localizedDescription }
                    lastAntigravityFetch = Date()
                }
                redraw()
            }
        }
    }

    private func refreshUsage() {
        guard !ledgerBusy else { return }
        ledgerBusy = true
        let windowStart = store.claudeLimits?.session?.resetsAt.map { $0.addingTimeInterval(-5 * 3600) }
        ledger.refresh(windowStart: windowStart, progress: { [weak self] msg in
            DispatchQueue.main.async { self?.store.indexing = msg }
        }, completion: { [weak self] claude, grok, bedrock, opencode, codex, antigravity, lastActivity in
            DispatchQueue.main.async {
                guard let self else { return }
                self.store.claudeUsage = claude
                self.store.grokUsage = grok
                self.store.bedrockLocalUsage = bedrock
                self.store.opencodeUsage = opencode
                self.store.codexUsage = codex
                self.store.antigravityUsage = antigravity
                self.store.usageUpdated = Date()
                self.ledgerBusy = false
                self.keepAwake.agentActivity = lastActivity
                self.syncAwake()
            }
        })
    }

    private func refreshBedrock() {
        guard !bedrockBusy else { return }
        bedrockBusy = true
        store.bedrockConfig = BedrockClient.config()
        Task { @MainActor in
            defer { bedrockBusy = false }
            do {
                let u = try await bedrockClient.fetch()
                store.bedrockCloud = u
                store.bedrockCloudUsage = Ledger.summarize(u.hours, windowStart: nil)
                store.bedrockError = nil
            } catch ClientError.notConfigured {
                store.bedrockCloud = nil
                store.bedrockCloudUsage = nil
                store.bedrockError = nil
            } catch {
                store.bedrockError = error.localizedDescription
            }
        }
    }

    /// Asks for the AWS profile and regions to read Bedrock metrics from.
    private func configureBedrock() {
        popover.performClose(nil)
        let current = BedrockClient.config()
        let alert = NSAlert()
        alert.messageText = "AWS Bedrock"
        alert.informativeText = "Headroom reads Claude token counts from CloudWatch in these regions with the AWS CLI. "
            + "The profile needs cloudwatch:GetMetricData. Leave a field empty to use the AWS defaults."
        let profile = NSTextField(string: UserDefaults.standard.string(forKey: Prefs.bedrockProfile) ?? "")
        profile.placeholderString = current?.profile ?? "default"
        let regions = NSTextField(string: UserDefaults.standard.string(forKey: Prefs.bedrockRegions) ?? "")
        regions.placeholderString = current?.regions.joined(separator: ", ").nilIfEmpty ?? "us-east-1, us-west-2"
        let stack = NSStackView(views: [NSTextField(labelWithString: "Profile"), profile,
                                        NSTextField(labelWithString: "Regions (comma-separated)"), regions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.frame = NSRect(x: 0, y: 0, width: 280, height: 96)
        [profile, regions].forEach { $0.widthAnchor.constraint(equalToConstant: 280).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(profile.stringValue.trimmingCharacters(in: .whitespaces), forKey: Prefs.bedrockProfile)
        UserDefaults.standard.set(regions.stringValue.trimmingCharacters(in: .whitespaces), forKey: Prefs.bedrockRegions)
        refreshBedrock()
    }

    // MARK: Keep awake

    private func setAwake(_ session: AwakeSession) {
        keepAwake.set(session)
        syncAwake()
        redraw()
    }

    /// Mirrors the assertion state into the store, publishing only on change so the popover is not re-rendered.
    private func syncAwake() {
        keepAwake.update()
        let until = keepAwake.manual ? keepAwake.until : nil
        if store.awakeUntil != until { store.awakeUntil = until }
        if store.awakeForAgents != keepAwake.agentsWorking { store.awakeForAgents = keepAwake.agentsWorking }
    }

    // MARK: Popover

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        // Option-click toggles keep awake without opening the dashboard.
        // Read the live key state: the status item may be hosted outside the app, so the current event can lack modifiers.
        if NSEvent.modifierFlags.contains(.option) {
            setAwake(keepAwake.manual ? .off : .indefinitely)
            return
        }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        hover?.hide()
        refreshNetInterface()
        if !Prefs.bool(Prefs.showNet) {
            // Fold hidden traffic into totals and prime the baseline so the first live tick is a 1-tick rate.
            syncNetworkTotals()
        }
        let actions = PopoverActions(
            refresh: { [weak self] in
                self?.refreshLimits(force: true)
                self?.refreshUsage()
                self?.refreshBedrock()
            },
            configureBedrock: { [weak self] in self?.configureBedrock() },
            quit: { NSApp.terminate(nil) },
            keepAwake: { [weak self] in self?.setAwake($0) },
            checkForUpdates: { [weak self] in self?.checkForUpdates() })
        let host = NSHostingController(rootView: PopoverView(store: store, actions: actions))
        host.sizingOptions = .preferredContentSize
        // If the popover would still exceed the display's usable height, scroll the body and keep the footer pinned.
        let screenHeight = button.window?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 800
        let maxHeight = screenHeight - 48
        if host.sizeThatFits(in: NSSize(width: 1000, height: 2000)).height > maxHeight {
            host.rootView = PopoverView(store: store, actions: actions, maxBodyHeight: max(300, maxHeight - 64))
        }
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        refreshLimits(all: true)
        NSApp.activate(ignoringOtherApps: true)
        // Without a key window the first click only focuses the popover and closes any menu it opened.
        host.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        // Drop the SwiftUI tree so nothing renders while the popover is hidden.
        popover.contentViewController = nil
        if !Prefs.bool(Prefs.showNet) { store.net = nil }
    }
}

// MARK: - Updates

/// Headroom has no Dock icon, so an update found by a scheduled check badges the dashboard footer instead of
/// opening a window over whatever the user is doing (Sparkle's gentle reminders). The badge opens Sparkle's dialog.
extension AppDelegate: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { store.update = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() {
        store.update = nil
    }
}

// MARK: - Snapshot mode (`Headroom --snapshot <dir>`): renders the strip and popover to PNGs, then exits.

extension AppDelegate {
    @MainActor fileprivate func writeSnapshots() {
        guard let dir = snapshotDir else { return }
        refreshNetInterface()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var strip = NSImage()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            strip = StatusRenderer.render(store, dark: appearance == .darkAqua)
            let scale: CGFloat = 4
            let size = NSSize(width: strip.size.width * scale, height: strip.size.height * scale)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                (appearance == .darkAqua ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                NSRect(origin: .zero, size: size).fill()
                strip.draw(in: NSRect(origin: .zero, size: size))
            }
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("strip-\(name).png"))
        }
        print("strip width pt:", strip.size.width)

        let view = PopoverView(store: store, actions: PopoverActions(refresh: {}, configureBedrock: {}, quit: {}, keepAwake: { _ in },
                                                                 checkForUpdates: {}))
            .background(Color(nsColor: NSColor(white: 0.13, alpha: 1)))
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let cg = renderer.cgImage {
            try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("popover.png"))
        }
        ledger.flush()
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
