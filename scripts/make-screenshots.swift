// Renders privacy-safe README showcase images into docs/ using Headroom's own real SwiftUI & AppKit views:
//   - docs/screenshot.png  (macOS menu bar strip + full balanced dashboard)
//   - docs/menubar.png     (monochrome vs. colored menu bar strips, dark & light)
//   - docs/hover.png       (live hover panels for CPU, Network, and AI limits)
//
// Usage:
//   swiftc -O scripts/make-screenshots.swift \
//     Sources/Headroom/{Clients,Consumers,FastJSON,Hover,KeepAwake,Ledger,PopoverView,StatusRenderer,Store,SystemSampler,Util}.swift \
//     -framework IOKit -framework SystemConfiguration -framework ServiceManagement -lsqlite3 \
//     -o /tmp/make-screenshots && /tmp/make-screenshots
import AppKit
import SwiftUI

// MARK: - Deterministic Demo Data

@MainActor
func makeDemoStore(highSeverity: Bool = false) -> Store {
    let store = Store()
    let now = Date()

    // Realistic oscillating histories (120 points)
    let cpuSeries: [Double] = (0..<120).map { i in
        let t = Double(i)
        let base = 24.0 + 7.5 * sin(t * 0.14) + 4.2 * cos(t * 0.31) + (i > 95 ? Double(i - 95) * 0.25 : 0)
        return min(max(base, 6), 88)
    }
    let gpuSeries: [Double] = (0..<120).map { i in
        let t = Double(i)
        let spike = (i > 70 && i < 92) ? 18.0 * sin(Double(i - 70) / 22.0 * .pi) : 0
        return min(max(14.0 + 5.5 * sin(t * 0.19 + 1.2) + spike, 4), 76)
    }
    let memSeries: [Double] = (0..<120).map { i in
        let base = highSeverity ? 82.0 : 57.5
        return base + 1.4 * sin(Double(i) * 0.05) + Double(i) * 0.01
    }
    let downSeries: [Double] = (0..<120).map { i in
        let t = Double(i)
        let burst = (i > 84 && i < 108) ? 3_800_000.0 * sin(Double(i - 84) / 24.0 * .pi) : 0
        return max(120_000 + 650_000 * abs(sin(t * 0.17)) + burst, 20_000)
    }
    let upSeries: [Double] = (0..<120).map { i in
        let t = Double(i)
        return max(40_000 + 280_000 * abs(cos(t * 0.21 + 0.7)), 10_000)
    }

    let cores: [Double] = [52, 44, 38, 61, 29, 34, 48, 22, 18, 26, 31, 15, 19, 12, 24, 17]
    let memTotal: UInt64 = 64 * 1_073_741_824
    let memPct = highSeverity ? 0.83 : 0.58
    let memUsed = UInt64(Double(memTotal) * memPct)
    let midnight = Calendar.current.startOfDay(for: now)

    for i in 0..<120 {
        let isLast = (i == 119)
        let ts = now.addingTimeInterval(Double(i - 119))
        let cpuVal = isLast ? (highSeverity ? 78.0 : 28.0) : cpuSeries[i]
        let gpuVal = isLast ? 19.0 : gpuSeries[i]
        let memVal = isLast ? (memPct * 100.0) : memSeries[i]
        let downVal = isLast ? 4_404_019.0 : downSeries[i]
        let upVal = isLast ? 389_120.0 : upSeries[i]

        store.cpuHistory.append(Point(id: i, t: ts, v: cpuVal))
        store.gpuHistory.append(Point(id: i, t: ts, v: gpuVal))
        store.memHistory.append(Point(id: i, t: ts, v: memVal))
        store.netDownHistory.append(Point(id: i, t: ts, v: downVal))
        store.netUpHistory.append(Point(id: i, t: ts, v: upVal))

        if isLast {
            store.cpu = CPUSample(total: cpuVal, user: highSeverity ? 64 : 22, system: highSeverity ? 14 : 6, cores: cores)
            store.gpu = gpuVal
            store.gpuSample = GPUSample(device: gpuVal, renderer: 21, tiler: 14,
                                        memoryInUse: UInt64(4.2 * 1_073_741_824), cores: 32)
            store.memory = MemSample(used: memUsed, total: memTotal,
                                     app: UInt64(Double(memUsed) * 0.62),
                                     wired: UInt64(Double(memUsed) * 0.22),
                                     compressed: UInt64(Double(memUsed) * 0.16),
                                     cached: UInt64(14.5 * 1_073_741_824),
                                     swapUsed: UInt64(0.4 * 1_073_741_824),
                                     pressure: highSeverity ? 2 : 1)
            let net = NetSample(down: downVal, up: upVal,
                                totalDown: UInt64(3.4 * 1_073_741_824),
                                totalUp: UInt64(412 * 1_048_576),
                                since: midnight)
            store.net = net
            store.netTotals = NetTotals(down: net.totalDown, up: net.totalUp, since: net.since)
        }
    }

    store.battery = BatterySample(
        percent: 86, charging: true, pluggedIn: true, charged: false,
        minutesToEmpty: nil, minutesToFull: 34,
        watts: 38.4, adapterWatts: 96, cycles: 112, health: 96.4, temperature: nil
    )
    store.netInterface = NetInterface(name: "en0", displayName: "Wi-Fi", address: "192.168.1.42")

    // Claude Code limits
    let claudeSession = LimitEntry(id: "s", name: "Session (5h)", percent: highSeverity ? 82 : 34,
                                   resetsAt: now.addingTimeInterval(2 * 3600 + 14 * 60), window: 5 * 3600)
    let claudeWeekly = LimitEntry(id: "w", name: "Weekly", percent: highSeverity ? 92 : 61,
                                  resetsAt: now.addingTimeInterval(2 * 86400 + 18 * 3600), window: 7 * 86400)
    let claudeSonnet = LimitEntry(id: "m", name: "Weekly Sonnet", percent: 48,
                                  resetsAt: now.addingTimeInterval(2 * 86400 + 18 * 3600), window: 7 * 86400)
    let claudeSpend = LimitEntry(id: "spend", name: "Usage credits", percent: 28.4,
                                 resetsAt: now.addingTimeInterval(12 * 86400), window: 30 * 86400,
                                 note: "$28.40 of $100.00")
    store.claudeAvailable = true
    store.claudeLimits = ClaudeLimits(
        session: claudeSession, weekly: claudeWeekly, model: claudeSonnet,
        all: [claudeSession, claudeWeekly, claudeSonnet],
        plan: "Max 20x", spend: claudeSpend, fetchedAt: now
    )

    // Antigravity limits
    store.antigravityAvailable = true
    store.antigravityLimits = AntigravityLimits(
        groups: [
            AntigravityGroup(name: "Gemini", limits: [
                LimitEntry(id: "g-5h", name: "Session (5h)", percent: 22, resetsAt: now.addingTimeInterval(3 * 3600 + 12 * 60), window: 5 * 3600),
                LimitEntry(id: "g-w", name: "Weekly", percent: 41, resetsAt: now.addingTimeInterval(4 * 86400 + 9 * 3600), window: 7 * 86400),
            ]),
            AntigravityGroup(name: "Claude & GPT", limits: [
                LimitEntry(id: "3p-5h", name: "Session (5h)", percent: 9, resetsAt: now.addingTimeInterval(3 * 3600 + 12 * 60), window: 5 * 3600),
                LimitEntry(id: "3p-w", name: "Weekly", percent: 14, resetsAt: now.addingTimeInterval(4 * 86400 + 9 * 3600), window: 7 * 86400),
            ]),
        ],
        fetchedAt: now
    )

    // Codex limits
    store.codexAvailable = true
    store.codexLimits = CodexLimits(
        all: [
            LimitEntry(id: "cx-5h", name: "Session (5h)", percent: 18, resetsAt: now.addingTimeInterval(3 * 3600 + 40 * 60), window: 5 * 3600),
            LimitEntry(id: "cx-w", name: "Weekly", percent: 35, resetsAt: now.addingTimeInterval(5 * 86400 + 14 * 3600), window: 7 * 86400),
        ],
        plan: "Plus",
        spend: LimitEntry(id: "cx-spend", name: "Spend limit", percent: 24, resetsAt: now.addingTimeInterval(14 * 86400)),
        credits: "142 credits left",
        fetchedAt: now
    )

    // Synthetic 30-day token usage across Claude, Codex, Antigravity, OpenCode
    let cal = Calendar.current
    let today = cal.startOfDay(for: now)
    let monthStart = cal.date(byAdding: .day, value: -29, to: today)!

    func makeBars(family: String, dailyBaseCost: Double, tokensPerDollar: Double, phase: Double) -> [DayBar] {
        (0..<30).compactMap { d in
            let day = cal.date(byAdding: .day, value: d, to: monthStart)!
            let wd = cal.component(.weekday, from: day)
            let weekendFactor = (wd == 1 || wd == 7) ? 0.35 : 1.0
            let wave = 0.55 + 0.65 * abs(sin(Double(d) * 0.42 + phase))
            let spike = (d == 22 && family == "Opus") ? 1.8 : 1.0
            let cost = dailyBaseCost * weekendFactor * wave * spike
            guard cost > 0.2 else { return nil }
            return DayBar(day: day, family: family, tokens: Int(cost * tokensPerDollar), cost: cost)
        }
    }

    let opusBars = makeBars(family: "Opus", dailyBaseCost: 13.5, tokensPerDollar: 720_000, phase: 0.3)
    let sonnetBars = makeBars(family: "Sonnet", dailyBaseCost: 6.2, tokensPerDollar: 1_150_000, phase: 1.1)
    let haikuBars = makeBars(family: "Haiku", dailyBaseCost: 1.4, tokensPerDollar: 2_600_000, phase: 2.0)
    let geminiBars = makeBars(family: "Gemini", dailyBaseCost: 6.8, tokensPerDollar: 1_450_000, phase: 0.9)
    let gptBars = makeBars(family: "GPT", dailyBaseCost: 2.9, tokensPerDollar: 1_100_000, phase: 1.8)
    let glmBars = makeBars(family: "GLM", dailyBaseCost: 0.8, tokensPerDollar: 3_200_000, phase: 2.6)

    func summarizeBars(_ bars: [DayBar], models: [(String, Double)]) -> UsageSummary {
        let weekStart = cal.date(byAdding: .day, value: -6, to: today)!
        var s = UsageSummary(monthStart: monthStart)
        s.bars = bars
        for b in bars {
            s.month.tokens += b.tokens; s.month.cost += b.cost
            if b.day >= weekStart { s.week.tokens += b.tokens; s.week.cost += b.cost }
            if b.day >= today { s.today.tokens += b.tokens; s.today.cost += b.cost }
        }
        s.models = models.map { name, share in
            ModelRow(model: name, tokens: Int(Double(s.month.tokens) * share), cost: s.month.cost * share)
        }
        return s
    }

    store.claudeUsage = summarizeBars(opusBars + sonnetBars + haikuBars, models: [
        ("claude-opus-4-6", 0.56),
        ("claude-sonnet-4-6", 0.34),
        ("claude-haiku-4-5", 0.10),
    ])
    store.antigravityUsage = summarizeBars(geminiBars, models: [
        ("gemini-2.5-pro", 0.78),
        ("gemini-2.5-flash", 0.22),
    ])
    store.codexUsage = summarizeBars(gptBars, models: [
        ("gpt-5.2-codex", 1.0),
    ])
    store.opencodeUsage = summarizeBars(glmBars, models: [
        ("glm-4.7", 1.0),
    ])

    store.usageUpdated = now.addingTimeInterval(-3)
    store.awakeUntil = now.addingTimeInterval(2 * 3600)
    return store
}

// MARK: - Helpers

func savePrefs(_ keys: [String]) -> [String: Any?] {
    var old: [String: Any?] = [:]
    for k in keys { old[k] = UserDefaults.standard.object(forKey: k) }
    return old
}

func restorePrefs(_ old: [String: Any?]) {
    for (k, v) in old {
        if let v { UserDefaults.standard.set(v, forKey: k) }
        else { UserDefaults.standard.removeObject(forKey: k) }
    }
}

/// Renders a SwiftUI view via a real offscreen `NSHostingView` inside an `NSWindow` so native AppKit
/// controls (segmented pickers, menus, toolbar buttons) render faithfully without `ImageRenderer` placeholders.
@MainActor
func renderHostedView<V: View>(_ view: V, scale: CGFloat = 2) -> (NSBitmapImageRep, NSSize) {
    let host = NSHostingView(rootView: view)
    host.appearance = NSAppearance(named: .darkAqua)
    let fitting = host.fittingSize
    let size = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
    host.frame = NSRect(origin: .zero, size: size)

    let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                       styleMask: [.borderless], backing: .buffered, defer: false)
    win.isOpaque = false
    win.backgroundColor = .clear
    win.appearance = NSAppearance(named: .darkAqua)
    win.contentView = host
    win.layoutIfNeeded()
    host.layoutSubtreeIfNeeded()
    // Pump the run loop briefly so SwiftUI Charts & AppKit controls finish laying out before rasterizing.
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    host.layoutSubtreeIfNeeded()

    let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                               pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    win.orderOut(nil)
    return (rep, size)
}

@MainActor
func renderView<V: View>(_ view: V, scale: CGFloat = 2) -> CGImage {
    let renderer = ImageRenderer(content: view)
    renderer.scale = scale
    guard let cg = renderer.cgImage else { fatalError("ImageRenderer produced nil image") }
    return cg
}

func drawBitmap(size: NSSize, scale: CGFloat = 2, _ draw: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                               pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, to path: String) {
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
    print("Wrote \(path) (\(rep.pixelsWide)x\(rep.pixelsHigh))")
}

func renderStrip(_ store: Store, colored: Bool, dark: Bool) -> NSImage {
    UserDefaults.standard.set(colored, forKey: Prefs.colorMenuBar)
    var img = NSImage()
    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
        img = StatusRenderer.render(store, dark: dark)
    }
    return img
}

func drawSystemIcon(_ name: String, at x: CGFloat, midY: CGFloat, color: NSColor) -> CGFloat {
    let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium).applying(.init(paletteColors: [color]))
    guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return x }
    img.draw(in: NSRect(x: x, y: midY - img.size.height / 2, width: img.size.width, height: img.size.height))
    return x + img.size.width + 13
}

// MARK: - 1. Hero Screenshot (Menu Bar + Full Dashboard)

@MainActor
func generateHeroScreenshot(_ store: Store) {
    let actions = PopoverActions(refresh: {}, configureBedrock: {}, quit: {}, keepAwake: { _ in }, checkForUpdates: {})
    let popView = PopoverView(store: store, actions: actions)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: NSColor(srgbRed: 0.125, green: 0.130, blue: 0.145, alpha: 0.98)))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.11), lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)

    let (popRep, popSize) = renderHostedView(popView, scale: 2)
    let popImg = NSImage(size: popSize)
    popImg.addRepresentation(popRep)

    let padX: CGFloat = 24
    let padBottom: CGFloat = 24
    let barH: CGFloat = 30
    let gapBelowBar: CGFloat = 10
    let totalSize = NSSize(width: popSize.width + padX * 2, height: barH + gapBelowBar + popSize.height + padBottom)

    let strip = renderStrip(store, colored: false, dark: true)

    let rep = drawBitmap(size: totalSize, scale: 2) {
        let full = NSRect(origin: .zero, size: totalSize)
        // Outer rounded desktop frame
        let framePath = NSBezierPath(roundedRect: full, xRadius: 16, yRadius: 16)
        framePath.addClip()

        // Subtle macOS Sequoia-style dark wallpaper gradient
        NSGradient(colors: [
            NSColor(srgbRed: 0.08, green: 0.09, blue: 0.13, alpha: 1),
            NSColor(srgbRed: 0.12, green: 0.14, blue: 0.21, alpha: 1),
            NSColor(srgbRed: 0.09, green: 0.11, blue: 0.16, alpha: 1),
        ])!.draw(in: full, angle: -35)

        // Top macOS menu bar
        let barRect = NSRect(x: 0, y: totalSize.height - barH, width: totalSize.width, height: barH)
        NSColor(srgbRed: 0.09, green: 0.095, blue: 0.115, alpha: 0.92).setFill()
        barRect.fill()
        NSColor(white: 1, alpha: 0.10).setFill()
        NSRect(x: 0, y: barRect.minY, width: totalSize.width, height: 0.5).fill()

        let barMidY = barRect.midY
        // Right-side macOS system items (Wi-Fi, Control Center, Clock)
        let clockStr = NSAttributedString(string: "Mon 9:41 AM", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor(white: 1, alpha: 0.88),
        ])
        let rightPad: CGFloat = 14
        let clockX = totalSize.width - rightPad - clockStr.size().width
        clockStr.draw(at: NSPoint(x: clockX, y: barMidY - clockStr.size().height / 2))

        let sysColor = NSColor(white: 1, alpha: 0.85)
        let ccX = clockX - 24
        _ = drawSystemIcon("switch.2", at: ccX, midY: barMidY, color: sysColor)
        let wifiX = ccX - 24
        _ = drawSystemIcon("wifi", at: wifiX, midY: barMidY, color: sysColor)

        // Active Headroom status item pill highlight + real rendered template strip
        let pillPadX: CGFloat = 8
        let pillW = strip.size.width + pillPadX * 2
        let pillX = wifiX - 14 - pillW
        let pillRect = NSRect(x: pillX, y: barMidY - 11, width: pillW, height: 22)
        NSColor(white: 1, alpha: 0.14).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5).fill()

        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            let tinted = NSImage(size: strip.size, flipped: false) { r in
                strip.draw(in: r)
                NSColor(white: 1, alpha: 0.95).set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: pillX + pillPadX, y: barMidY - strip.size.height / 2,
                                   width: strip.size.width, height: strip.size.height))
        }

        // Subtle popover shadow + real PopoverView
        let popRect = NSRect(x: padX, y: padBottom, width: popSize.width, height: popSize.height)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.55)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.set()
        NSColor(white: 0.12, alpha: 1).setFill()
        NSBezierPath(roundedRect: popRect, xRadius: 16, yRadius: 16).fill()
        NSGraphicsContext.restoreGraphicsState()

        popImg.draw(in: popRect)
    }

    writePNG(rep, to: "docs/screenshot.png")
}

// MARK: - 2. Menu Bar Strip Showcase (Monochrome vs. Colored, Dark & Light)

@MainActor
func generateMenuBarShowcase(_ normalStore: Store, _ warnStore: Store) {
    let monoDark = renderStrip(normalStore, colored: false, dark: true)
    let colorDark = renderStrip(warnStore, colored: true, dark: true)
    let monoLight = renderStrip(normalStore, colored: false, dark: false)
    let colorLight = renderStrip(warnStore, colored: true, dark: false)

    let maxW = max(monoDark.size.width, colorDark.size.width)
    let stripScale: CGFloat = 1.65
    let labelW: CGFloat = 148
    let padX: CGFloat = 24
    let padY: CGFloat = 20
    let rowH: CGFloat = 52
    let rowGap: CGFloat = 12
    let totalW = max(720, ceil(padX * 2 + labelW + maxW * stripScale + 36))
    let totalH = padY * 2 + rowH * 4 + rowGap * 3

    struct Row {
        let label: String
        let sub: String
        let strip: NSImage
        let dark: Bool
        let template: Bool
    }
    let rows: [Row] = [
        Row(label: "Monochrome", sub: "Dark menu bar", strip: monoDark, dark: true, template: true),
        Row(label: "Colored + alerts", sub: "Dark menu bar", strip: colorDark, dark: true, template: false),
        Row(label: "Monochrome", sub: "Light menu bar", strip: monoLight, dark: false, template: true),
        Row(label: "Colored + alerts", sub: "Light menu bar", strip: colorLight, dark: false, template: false),
    ]

    let rep = drawBitmap(size: NSSize(width: totalW, height: totalH), scale: 2) {
        let bounds = NSRect(origin: .zero, size: NSSize(width: totalW, height: totalH))
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).addClip()
        NSColor(srgbRed: 0.10, green: 0.105, blue: 0.125, alpha: 1).setFill()
        bounds.fill()

        for (i, row) in rows.enumerated() {
            let y = totalH - padY - CGFloat(i + 1) * rowH - CGFloat(i) * rowGap

            // Left label
            let titleAttr = NSAttributedString(string: row.label, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor(white: 1, alpha: 0.92),
            ])
            let subAttr = NSAttributedString(string: row.sub, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor(white: 1, alpha: 0.50),
            ])
            titleAttr.draw(at: NSPoint(x: padX, y: y + rowH / 2 + 1))
            subAttr.draw(at: NSPoint(x: padX, y: y + rowH / 2 - 15))

            // Simulated macOS menu bar pill
            let barX = padX + labelW
            let barW = totalW - barX - padX
            let barRect = NSRect(x: barX, y: y + 4, width: barW, height: rowH - 8)
            let barBG = row.dark ? NSColor(srgbRed: 0.155, green: 0.16, blue: 0.185, alpha: 1)
                                 : NSColor(srgbRed: 0.925, green: 0.93, blue: 0.945, alpha: 1)
            barBG.setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 10, yRadius: 10).fill()
            (row.dark ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 0, alpha: 0.08)).setStroke()
            let strokePath = NSBezierPath(roundedRect: barRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
            strokePath.lineWidth = 1
            strokePath.stroke()

            let drawW = row.strip.size.width * stripScale
            let drawH = row.strip.size.height * stripScale
            let dest = NSRect(x: barRect.minX + 16, y: barRect.midY - drawH / 2, width: drawW, height: drawH)

            if row.template {
                let tintColor = row.dark ? NSColor(white: 1, alpha: 0.94) : NSColor(white: 0.10, alpha: 0.94)
                let tinted = NSImage(size: row.strip.size, flipped: false) { r in
                    row.strip.draw(in: r)
                    tintColor.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: dest)
            } else {
                row.strip.draw(in: dest)
            }
        }
    }

    writePNG(rep, to: "docs/menubar.png")
}

// MARK: - 3. Hover Panels Showcase (CPU, Network, Claude Limits)

@MainActor
func generateHoverShowcase(_ store: Store) {
    func renderHoverCard(kind: SegmentKind, consumers: [Consumer] = []) -> CGImage {
        let model = HoverModel()
        model.kind = kind
        model.consumers = consumers
        let view = HoverView(model: model, store: store)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: NSColor(srgbRed: 0.155, green: 0.160, blue: 0.180, alpha: 0.98)))
            )
            .environment(\.colorScheme, .dark)
        return renderView(view, scale: 2)
    }

    let cpuCard = renderHoverCard(kind: .cpu, consumers: [
        Consumer(name: "Xcode", value: 42.1, label: "42.1%"),
        Consumer(name: "Claude Code", value: 18.4, label: "18.4%"),
        Consumer(name: "Ghostty", value: 7.2, label: "7.2%"),
        Consumer(name: "Safari", value: 4.8, label: "4.8%"),
        Consumer(name: "OrbStack", value: 2.9, label: "2.9%"),
    ])
    let netCard = renderHoverCard(kind: .network, consumers: [
        Consumer(name: "OrbStack", value: 3_250_000, label: "↓ 3.1 MB/s"),
        Consumer(name: "Claude Code", value: 655_360, label: "↓ 640 KB/s"),
        Consumer(name: "Safari", value: 296_960, label: "↓ 290 KB/s"),
        Consumer(name: "Xcode", value: 184_320, label: "↑ 180 KB/s"),
        Consumer(name: "Slack", value: 43_008, label: "↓ 42 KB/s"),
    ])
    let agyCard = renderHoverCard(kind: .antigravity)

    let cards = [cpuCard, netCard, agyCard]
    let sizes = cards.map { NSSize(width: CGFloat($0.width) / 2, height: CGFloat($0.height) / 2) }
    let pad: CGFloat = 22
    let gap: CGFloat = 16
    let maxH = sizes.map(\.height).max() ?? 160
    let totalW = pad * 2 + sizes.reduce(0) { $0 + $1.width } + gap * CGFloat(cards.count - 1)
    let totalH = pad * 2 + maxH

    let rep = drawBitmap(size: NSSize(width: totalW, height: totalH), scale: 2) {
        let bounds = NSRect(origin: .zero, size: NSSize(width: totalW, height: totalH))
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).addClip()
        NSGradient(colors: [
            NSColor(srgbRed: 0.085, green: 0.095, blue: 0.135, alpha: 1),
            NSColor(srgbRed: 0.125, green: 0.140, blue: 0.200, alpha: 1),
        ])!.draw(in: bounds, angle: -25)

        var x = pad
        for (cg, s) in zip(cards, sizes) {
            let rect = NSRect(x: x, y: (totalH - s.height) / 2, width: s.width, height: s.height)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor(white: 0, alpha: 0.45)
            shadow.shadowBlurRadius = 16
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            shadow.set()
            NSColor(white: 0.15, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            NSGraphicsContext.restoreGraphicsState()

            NSImage(cgImage: cg, size: s).draw(in: rect)
            x += s.width + gap
        }
    }

    writePNG(rep, to: "docs/hover.png")
}

// MARK: - Entry Point

@main
struct ScreenshotRunner {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let prefKeys = [
            Prefs.showCPU, Prefs.showGPU, Prefs.showMem, Prefs.showBattery, Prefs.showNet,
            Prefs.showClaude, Prefs.showGrok, Prefs.showCodex, Prefs.showAntigravity, Prefs.colorMenuBar,
        ]
        let savedPrefs = savePrefs(prefKeys)
        defer { restorePrefs(savedPrefs) }

        UserDefaults.standard.set(true, forKey: Prefs.showCPU)
        UserDefaults.standard.set(true, forKey: Prefs.showGPU)
        UserDefaults.standard.set(true, forKey: Prefs.showMem)
        UserDefaults.standard.set(true, forKey: Prefs.showBattery)
        UserDefaults.standard.set(true, forKey: Prefs.showNet)
        UserDefaults.standard.set(true, forKey: Prefs.showClaude)
        UserDefaults.standard.set(false, forKey: Prefs.showGrok)
        UserDefaults.standard.set(true, forKey: Prefs.showCodex)
        UserDefaults.standard.set(true, forKey: Prefs.showAntigravity)

        let normal = makeDemoStore(highSeverity: false)
        let warn = makeDemoStore(highSeverity: true)
        generateHeroScreenshot(normal)
        generateMenuBarShowcase(normal, warn)
        generateHoverShowcase(normal)
    }
}
