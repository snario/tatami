// tatami-bar: an optional bar for tatami that sits over the macOS menu bar.
//
// Left: an optional logo, the workspaces (click one to switch) and the focused window's
// title. Right: menu-bar apps and tray plugins, the battery and the clock. Hover anywhere
// but a workspace or an icon for a moment and the bar fades out to show the real menu bar
// underneath; move the mouse away and it comes back. Hidden while the focused window is
// native fullscreen.
//
// It talks to tatami through its control socket, as "tatami <command>" does: "events
// --json" for instant redraws and "query ... --json" for the rest. Configuration is read from
// ~/.config/tatami/bar.conf (see bar/README.md); without one it follows the system
// appearance. "tatami-bar check" validates the file; SIGHUP reloads it.
import Cocoa
import IOKit.ps
import CoreAudio
import AudioToolbox

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// MARK: Configuration

enum FontDesign: String { case system, rounded, monospaced, serif }

struct BarConfig {
    var background: NSColor = .windowBackgroundColor
    var foreground: NSColor = .labelColor
    var muted: NSColor = .secondaryLabelColor
    var accent: NSColor = .controlAccentColor
    var accentText: NSColor = .white
    var hairline: NSColor = .separatorColor
    var batteryColor: NSColor? = nil      // foreground when unset
    var clockColor: NSColor? = nil        // foreground when unset
    var logoColor: NSColor? = nil         // accent when unset
    var fontSize: CGFloat = 13
    var design: FontDesign = .system
    var logo = ""
    var clockFormat = "EEE d MMM  HH:mm"
    var battery = true
    var title = true
    var hoverReveal = true
    var tray: [String] = []
    var tatami = ""
    var workspaces = 0                    // always show 1...n; 0 shows only those in use
    var focusFollowsMouse = false         // focus the window under the pointer once it rests
    var appNames = true                   // name each workspace after its apps
    var native = true                     // style native: menu-bar material, no outlines
    var wallpaper = false
    var material: NSVisualEffectView.Material = .headerView
    var leftOnly = true                   // span left: cover only left of the notch, keep the real menu-bar extras

    func font(_ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let d: NSFontDescriptor.SystemDesign
        switch design {
        case .system: return base
        case .rounded: d = .rounded
        case .monospaced: d = .monospaced
        case .serif: d = .serif
        }
        guard let desc = base.fontDescriptor.withDesign(d) else { return base }
        return NSFont(descriptor: desc, size: fontSize) ?? base
    }

    static var path: String { NSHomeDirectory() + "/.config/tatami/bar.conf" }

    // Line-based like tatami.conf: "<key> <value>", "#" starts a comment. A line with an
    // error is reported and skipped; the rest of the file still applies.
    static func load() -> (BarConfig, [String]) {
        var c = BarConfig()
        var errors: [String] = []
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return (c, []) }
        for (n, raw) in text.components(separatedBy: "\n").enumerated() {
            // A comment is a line starting with "#", or " # ..." after a value: "#f8f3ea" is a colour.
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { continue }
            if let c = line.range(of: #"\s#(\s|$)"#, options: .regularExpression) { line = String(line[..<c.lowerBound]) }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let key = parts[0]
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if let e = c.set(key, value) { errors.append("\(path):\(n + 1): \(e)") }
        }
        return (c, errors)
    }

    static func color(_ v: String) -> NSColor?? {
        if v == "system" { return .some(nil) }
        var h = v.hasPrefix("#") ? String(v.dropFirst()) : v
        if h.count == 6 { h += "ff" }
        guard h.count == 8, let n = UInt32(h, radix: 16) else { return nil }
        return .some(NSColor(srgbRed: CGFloat((n >> 24) & 0xff) / 255, green: CGFloat((n >> 16) & 0xff) / 255,
                             blue: CGFloat((n >> 8) & 0xff) / 255, alpha: CGFloat(n & 0xff) / 255))
    }

    static func flag(_ v: String) -> Bool? { ["on": true, "off": false, "yes": true, "no": false, "true": true, "false": false][v] }

    mutating func set(_ key: String, _ v: String) -> String? {
        let defaults = BarConfig()
        func col(_ apply: (NSColor?) -> Void) -> String? {
            guard let c = BarConfig.color(v) else { return "\(key): expected #rrggbb, #rrggbbaa or system, got '\(v)'" }
            apply(c); return nil
        }
        func bool(_ apply: (Bool) -> Void) -> String? {
            guard let b = BarConfig.flag(v) else { return "\(key): expected on or off, got '\(v)'" }
            apply(b); return nil
        }
        switch key {
        case "background": return col { background = $0 ?? defaults.background }
        case "foreground": return col { foreground = $0 ?? defaults.foreground }
        case "muted": return col { muted = $0 ?? defaults.muted }
        case "accent": return col { accent = $0 ?? defaults.accent }
        case "accent-text": return col { accentText = $0 ?? defaults.accentText }
        case "hairline": return col { hairline = $0 ?? defaults.hairline }
        case "battery-color": return col { batteryColor = $0 }
        case "clock-color": return col { clockColor = $0 }
        case "logo-color": return col { logoColor = $0 }
        case "font-size":
            guard let s = Double(v), s >= 8, s <= 24 else { return "font-size: expected a number from 8 to 24, got '\(v)'" }
            fontSize = CGFloat(s)
        case "font":
            guard let d = FontDesign(rawValue: v) else { return "font: expected system, rounded, monospaced or serif, got '\(v)'" }
            design = d
        case "logo": logo = v
        case "clock": clockFormat = v
        case "battery": return bool { battery = $0 }
        case "material":
            wallpaper = v == "wallpaper"
            if wallpaper { return nil }
            let m: [String: NSVisualEffectView.Material] = ["menu": .menu, "titlebar": .titlebar, "header": .headerView,
                "hud": .hudWindow, "under": .underWindowBackground, "sidebar": .sidebar, "popover": .popover,
                "window": .windowBackground, "sheet": .sheet, "tooltip": .toolTip, "content": .contentBackground,
                "fullscreen": .fullScreenUI, "selection": .selection]
            guard let x = m[v] else { return "material is wallpaper or one of " + m.keys.sorted().joined(separator: ", ") }
            material = x; return nil
        case "span":
            guard v == "left" || v == "full" else { return "span is left or full" }
            leftOnly = v == "left"; return nil
        case "style":
            guard v == "native" || v == "classic" else { return "style is native or classic" }
            native = v == "native"; return nil
        case "title": return bool { title = $0 }
        case "hover-reveal": return bool { hoverReveal = $0 }
        case "tray":
            guard !v.isEmpty, !v.contains(" ") else { return "tray: expected one bundle identifier, tailscale or sound, got '\(v)'" }
            tray.append(v)
        case "tatami": tatami = (v as NSString).expandingTildeInPath
        case "workspaces":
            guard let n = Int(v), n >= 0, n <= 32 else { return "workspaces: expected a number from 0 to 32, got '\(v)'" }
            workspaces = n
        case "focus-follows-mouse": return bool { focusFollowsMouse = $0 }
        case "app-names": return bool { appNames = $0 }
        default: return "unknown key '\(key)'"
        }
        return nil
    }
}

// MARK: Drawing

struct Workspace {
    let index: Int; let focused: Bool; let label: String; var windows: Int = 1
    var icons: [String] = []                // bundle ids of the apps on it, drawn as icons
}

// An NSMenuItem that runs a closure.
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
    static func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        item.target = action
        item.representedObject = action     // the menu item keeps its action alive
        return item
    }
}
// A menu-bar app shown in the bar: its icon, an optional status dot and text.
struct TrayItem { let id: String; let icon: NSImage; let dot: NSColor?; let text: String }

final class BarView: NSView {
    // Draw the same aspect-fill crop as the desktop. A clear panel would expose
    // the application menus under the workspace labels.
    private var backdrop: NSImage?
    func updateBackdrop(for screen: NSScreen) {
        backdrop = nil
        appearance = nil
        guard cfg.native, cfg.wallpaper, bounds.width > 0, bounds.height > 0,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return }
        let size = screen.frame.size
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale, height = image.size.height * scale
        let dest = NSRect(x: (size.width - width) / 2,
                          y: bounds.height - (size.height + height) / 2, width: width, height: height)
        let strip = NSImage(size: bounds.size)
        strip.lockFocus()
        image.draw(in: dest)
        // Continue the menu bar's lower shadow and one-pixel separator.
        let pixel = 1 / screen.backingScaleFactor
        NSGradient(starting: NSColor.black.withAlphaComponent(0.10), ending: .clear)?
            .draw(in: NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height * 0.5), angle: 90)
        NSColor.black.withAlphaComponent(0.38).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: pixel).fill()
        strip.unlockFocus()
        backdrop = strip
        appearance = NSAppearance(named: .darkAqua)
    }

    var cfg = BarConfig()
    var workspaces: [Workspace] = []
    var title = ""
    var status = ""
    var battery = ""
    var batteryLevel = -1, batteryCharging = false
    var leftLimit: CGFloat = 800
    // With Reduce Transparency on, macOS paints the menu bar flat: 30 points of one grey,
    // a one-pixel highlight, then a pixel that shows what is below. Paint the same.
    var solid = false
    var boxes: [(NSRect, Int)] = []
    var tray: [TrayItem] = []
    var trayRects: [(NSRect, String)] = []
    var onPick: ((Int) -> Void)?
    var onHover: ((Bool) -> Void)?
    var onTray: ((String) -> Void)?
    var onMenu: ((Int, NSView, NSRect) -> Void)?
    // The workspace under the pointer; its title scrolls when it does not fit.
    var hovered: Int?
    var marqueeStart = Date()
    var marqueeTimer: Timer?
    var truncated: Set<Int> = []
    static var iconCache: [String: NSImage] = [:]
    static func appIcon(_ bundle: String) -> NSImage? {
        if let i = iconCache[bundle] { return i }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        iconCache[bundle] = i
        return i
    }
    // A short fade when the highlight moves, so it glides instead of blinking.
    func crossfade() {
        wantsLayer = true
        let t = CATransition()
        t.type = .fade
        t.duration = 0.12
        t.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(t, forKey: "fade")
    }

    func hover(_ n: Int?) {
        guard n != hovered else { return }
        hovered = n
        marqueeStart = Date()
        marqueeTimer?.invalidate(); marqueeTimer = nil
        if n != nil {
            marqueeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 40, repeats: true) { [weak self] _ in
                guard let self, let h = self.hovered, self.truncated.contains(h) else { return }
                self.needsDisplay = true
            }
        }
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    func overBox(_ event: NSEvent) -> Int? {
        let p = convert(event.locationInWindow, from: nil)
        return boxes.first { $0.0.insetBy(dx: -2, dy: -6).contains(p) }?.1
    }
    func overTray(_ event: NSEvent) -> String? {
        let p = convert(event.locationInWindow, from: nil)
        return trayRects.first { $0.0.insetBy(dx: -4, dy: -6).contains(p) }?.1
    }
    func outside(_ event: NSEvent) -> Bool { overBox(event) == nil && overTray(event) == nil }
    override func mouseEntered(with event: NSEvent) { hover(overBox(event)); onHover?(outside(event)) }
    override func mouseMoved(with event: NSEvent) { hover(overBox(event)); onHover?(outside(event)) }
    override func mouseExited(with event: NSEvent) { hover(nil); onHover?(false) }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let n = overBox(event) { return openMenu(n) }
        if let n = overBox(event) { onPick?(n) } else if let id = overTray(event) { onTray?(id) }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let n = overBox(event) { openMenu(n) }
    }
    func openMenu(_ n: Int) {
        guard let r = boxes.first(where: { $0.1 == n })?.0 else { return }
        onMenu?(n, self, r)
    }

    func midY(_ h: CGFloat) -> CGFloat { ((bounds.height - h) / 2).rounded() }

    // An icon fitted into rect, keeping its shape. A template image (an SF Symbol) takes the
    // foreground colour, so it follows the palette and dark mode.
    func drawIcon(_ image: NSImage, in rect: NSRect) {
        let s = image.size
        let k = s.width > 0 && s.height > 0 ? min(rect.width / s.width, rect.height / s.height) : 1
        let fit = NSRect(x: rect.midX - s.width * k / 2, y: rect.midY - s.height * k / 2, width: s.width * k, height: s.height * k)
        guard image.isTemplate else { image.draw(in: fit); return }
        let color = cfg.foreground
        NSImage(size: s, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }.draw(in: fit)
    }

    override func draw(_ dirty: NSRect) {
        let native = cfg.native
        let bold = cfg.font(native ? .semibold : .bold), text = cfg.font(native ? .regular : .medium)
        backdrop?.draw(in: bounds)
        if native && solid {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let px = 1 / (window?.backingScaleFactor ?? 2)
            NSColor.clear.setFill()
            bounds.fill()
            // The menu bar paints these as raw values of the display, not as sRGB colours.
            let level: CGFloat = dark ? 32 / 255 : 218 / 255
            let space = window?.screen?.colorSpace ?? .deviceRGB
            NSColor(colorSpace: space, components: [level, level, level, 1], count: 4).setFill()
            NSRect(x: 0, y: 2 * px, width: bounds.width, height: bounds.height - 2 * px).fill()
            let edge: CGFloat = dark ? 198 / 255 : 216 / 255
            NSColor(colorSpace: space, components: [edge, edge, edge, 1], count: 4).setFill()
            NSRect(x: 0, y: px, width: bounds.width, height: px).fill()
        }
        if !native {
            cfg.background.setFill()
            bounds.fill()
            cfg.hairline.setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        }
        boxes = []
        let bh: CGFloat = min(bounds.height - 10, 22)
        let by = midY(bh)
        var x: CGFloat = 12
        if !cfg.logo.isEmpty {
            let logo = NSAttributedString(string: cfg.logo, attributes: [.font: bold, .foregroundColor: cfg.logoColor ?? cfg.accent])
            let ls = logo.size()
            logo.draw(at: NSPoint(x: x, y: midY(ls.height)))
            x += ls.width + 12
        }
        truncated = []
        let iconSide: CGFloat = 15
        // Titles get as much room as there is: the longest cap up to 140 at which every pill
        // fits left of the notch; below 40 they go and each pill is its number and icons.
        func pillWidth(_ w: Workspace, _ cap: CGFloat) -> CGFloat {
            let ns = NSAttributedString(string: "\(w.index)", attributes: [.font: bold]).size()
            let n = w.icons.count
            let iconsW = n == 0 ? 0 : CGFloat(n) * iconSide + CGFloat(n - 1) * 3
            let lw = w.label.isEmpty || cap <= 0 ? 0
                : min(NSAttributedString(string: w.label, attributes: [.font: text]).size().width.rounded(.up), cap)
            let first: CGFloat = native ? 15 : 6
            var inner = ns.width
            if iconsW > 0 { inner += first + iconsW }
            if lw > 0 { inner += (iconsW > 0 ? 5 : first) + lw }
            return max(bh + 4, (inner + (native ? 18 : 16)).rounded()) + (native ? 4 : 5)
        }
        let room = leftLimit - x - (cfg.title && !title.isEmpty ? 180 : 8)
        var maxLabel: CGFloat = 140
        while maxLabel >= 40 && workspaces.reduce(0, { $0 + pillWidth($1, maxLabel) }) > room { maxLabel -= 4 }
        if maxLabel < 40 { maxLabel = 0 }
        for w in workspaces {
            let ink = native ? (w.windows == 0 && !w.focused ? NSColor.secondaryLabelColor : cfg.foreground)
                : w.focused ? cfg.accentText : (w.windows == 0 ? cfg.muted : cfg.foreground)
            let num = NSAttributedString(string: "\(w.index)", attributes: [.font: bold, .foregroundColor: native && w.focused ? NSColor.white : ink])
            let label = NSAttributedString(string: w.label, attributes: [.font: text, .foregroundColor: ink])
            let ns = num.size(), ls = label.size()
            let icons = w.icons.compactMap { BarView.appIcon($0) }
            let iconsW = icons.isEmpty ? 0 : CGFloat(icons.count) * iconSide + CGFloat(icons.count - 1) * 3
            let labelW = w.label.isEmpty || maxLabel == 0 ? 0 : min(ls.width.rounded(.up), maxLabel)
            // Native: [ N | icon title ], the number set off by a hairline.
            let first: CGFloat = native ? 15 : 6
            var inner = ns.width
            if iconsW > 0 { inner += first + iconsW }
            if labelW > 0 { inner += (iconsW > 0 ? 5 : first) + labelW }
            let rect = NSRect(x: x, y: by, width: max(bh + 4, (inner + (native ? 18 : 16)).rounded()), height: bh)
            if native {
                // Two tones: the number in a light cap on the left, the app side a subtle box.
                // The shown workspace and the hovered one are brighter.
                let a: CGFloat = w.focused ? 0.15 : hovered == w.index ? 0.08 : w.windows == 0 ? 0.03 : 0.045
                let shape = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                NSColor.labelColor.withAlphaComponent(a).setFill()
                shape.fill()
                let split = iconsW > 0 || labelW > 0 ? (rect.midX - inner / 2).rounded() + ns.width + 7 : rect.maxX
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                (w.focused ? cfg.accent : NSColor.labelColor.withAlphaComponent(w.windows == 0 ? 0.06 : 0.09)).setFill()
                NSRect(x: rect.minX, y: rect.minY, width: split - rect.minX, height: rect.height).fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                let pill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 7, yRadius: 7)
                if w.focused {
                    cfg.accent.setFill()
                    pill.fill()
                } else {
                    cfg.muted.setStroke()
                    pill.lineWidth = 1.5
                    pill.stroke()
                }
            }
            var cx = (rect.midX - inner / 2).rounded()
            num.draw(at: NSPoint(x: cx, y: (rect.midY - ns.height / 2).rounded()))
            cx += ns.width
            if iconsW > 0 {
                cx += first
                for icon in icons {
                    icon.draw(in: NSRect(x: cx, y: (rect.midY - iconSide / 2).rounded(), width: iconSide, height: iconSide))
                    cx += iconSide + 3
                }
                cx -= 3
            }
            if labelW > 0 {
                cx += iconsW > 0 ? 5 : first
                let ly = (rect.midY - ls.height / 2).rounded()
                let box = NSRect(x: cx, y: ly, width: labelW, height: ls.height)
                if ls.width > labelW { truncated.insert(w.index) }
                if ls.width > labelW && hovered == w.index {
                    // Marquee: rest a moment, then scroll the whole title past and round again.
                    let gap: CGFloat = 32, cycle = ls.width + gap
                    let t = Date().timeIntervalSince(marqueeStart) - 0.5
                    let off = t <= 0 ? 0 : CGFloat(t * 40).truncatingRemainder(dividingBy: cycle)
                    NSGraphicsContext.saveGraphicsState()
                    NSBezierPath(rect: box).addClip()
                    label.draw(at: NSPoint(x: cx - off, y: ly))
                    label.draw(at: NSPoint(x: cx - off + cycle, y: ly))
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    let para = NSMutableParagraphStyle()
                    para.lineBreakMode = .byTruncatingTail
                    // One line, cut by character, so the "…" lands at the end of the box.
                    NSAttributedString(string: w.label, attributes: [.font: text, .foregroundColor: ink, .paragraphStyle: para])
                        .draw(in: box)
                }
            }
            boxes.append((rect, w.index))
            x = rect.maxX + (native ? 4 : 5)
        }
        x += 12
        if cfg.title {
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let t = NSAttributedString(string: title, attributes: [
                .font: text, .foregroundColor: cfg.foreground, .paragraphStyle: para])
            let th = t.size().height
            let maxW = leftLimit - x - 16
            if maxW > 30 {
                t.draw(with: NSRect(x: x, y: midY(th), width: maxW, height: th),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }
        trayRects = []
        if cfg.leftOnly { return }          // the real menu bar's extras, battery and clock show on the right
        let r = NSMutableAttributedString()
        if cfg.battery && !battery.isEmpty {
            let ink = cfg.batteryColor ?? cfg.foreground
            r.append(NSAttributedString(string: battery + " ", attributes: [.font: text, .foregroundColor: ink]))
            // The macOS battery glyph: fill by level, a bolt inside while charging.
            let l = batteryLevel
            let name = batteryCharging ? "battery.100percent.bolt"
                : l >= 88 ? "battery.100percent" : l >= 63 ? "battery.75percent" : l >= 38 ? "battery.50percent"
                : l >= 13 ? "battery.25percent" : "battery.0percent"
            let conf = NSImage.SymbolConfiguration(pointSize: text.pointSize + 2, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [ink, l < 13 && !batteryCharging ? .systemRed : ink]))
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: "battery")?.withSymbolConfiguration(conf) {
                let a = NSTextAttachment()
                a.image = img
                a.bounds = NSRect(x: 0, y: (text.capHeight - img.size.height) / 2, width: img.size.width, height: img.size.height)
                r.append(NSAttributedString(attachment: a))
            }
            if !status.isEmpty { r.append(NSAttributedString(string: native ? "     " : "   ·   ", attributes: [.font: text, .foregroundColor: cfg.muted])) }
        }
        r.append(NSAttributedString(string: status, attributes: [.font: native ? text : bold, .foregroundColor: cfg.clockColor ?? cfg.foreground]))
        let rs = r.size()
        r.draw(at: NSPoint(x: bounds.width - rs.width - 12, y: midY(rs.height)))
        trayRects = []
        var limit = bounds.width - rs.width - 12 - (rs.width > 0 ? 18 : 0)
        for item in tray.reversed() {
            let label = NSAttributedString(string: item.text, attributes: [.font: text, .foregroundColor: cfg.muted])
            let lw = item.text.isEmpty ? 0 : label.size().width + 5
            let dw: CGFloat = item.dot == nil ? 0 : 9
            let w = 16 + dw + lw
            let x0 = limit - w
            let icon = NSRect(x: x0, y: midY(16), width: 16, height: 16)
            drawIcon(item.icon, in: icon)
            if let dot = item.dot {
                dot.setFill()
                NSBezierPath(ovalIn: NSRect(x: icon.maxX + 3, y: (bounds.height / 2 - 3).rounded(), width: 6, height: 6)).fill()
            }
            if lw > 0 { label.draw(at: NSPoint(x: icon.maxX + dw + 5, y: midY(label.size().height))) }
            trayRects.append((NSRect(x: x0, y: 0, width: w, height: bounds.height), item.id))
            limit = x0 - 14
        }
    }
}

final class ActionItem: NSMenuItem {
    let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc func fire() { DispatchQueue.global().async { self.run() } }
}

// MARK: Tray

// A tray entry is either a plugin, which has its own icon, status dot, text and a menu
// under its icon ("tray tailscale", "tray sound"), or a bundle identifier: that app's icon,
// and a click presses the app's real menu-bar item (needs the Accessibility permission).
// A new plugin conforms to TrayPlugin and is listed in Tray.init.
protocol TrayPlugin: AnyObject {
    // The name in bar.conf: "tray <name>".
    var name: String { get }
    func icon() -> NSImage
    // The status dot and text beside the icon. Called off the main thread.
    func state(_ cfg: BarConfig) -> (NSColor?, String)
    // Opens the plugin's menu under its icon; refresh redraws the tray.
    func menu(in view: NSView, at rect: NSRect, refresh: @escaping () -> Void)
    // Calls changed on the main thread when the state changes outside the bar.
    func watch(_ changed: @escaping () -> Void)
}

extension TrayPlugin {
    func state(_ cfg: BarConfig) -> (NSColor?, String) { (nil, "") }
    func watch(_ changed: @escaping () -> Void) {}
}

final class Tray {
    var icons: [String: NSImage] = [:]
    var plugins: [String: TrayPlugin] = [:]

    init() {
        let all: [TrayPlugin] = [Tailscale(tray: self), Sound()]
        plugins = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
    }

    func icon(_ id: String) -> NSImage { plugins[id]?.icon() ?? appIcon(id) }

    func appIcon(_ b: String) -> NSImage {
        if let i = icons[b] { return i }
        var i = NSImage(size: NSSize(width: 16, height: 16))
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) { i = NSWorkspace.shared.icon(forFile: url.path) }
        icons[b] = i
        return i
    }

    func extrasItem(_ bundle: String) -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, "AXExtrasMenuBar" as CFString, &bar) == .success, let b = bar else { return nil }
        var kids: CFTypeRef?
        AXUIElementCopyAttributeValue(b as! AXUIElement, kAXChildrenAttribute as CFString, &kids)
        return (kids as? [AXUIElement])?.first
    }

    func pressReal(_ bundle: String, then: @escaping () -> Void) {
        if let item = extrasItem(bundle) {
            // Pressing a menu-bar item can block until its menu closes: keep it off the main thread.
            DispatchQueue.global().async {
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                DispatchQueue.main.async(execute: then)
            }
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

// "tray tailscale": a menu of its own from the Tailscale CLI, always under the icon, with a
// status dot and the exit node in use.
final class Tailscale: TrayPlugin {
    static let bundles = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]
    let name = "tailscale"
    unowned let tray: Tray
    var tsStatus: [String: Any] = [:]

    init(tray: Tray) { self.tray = tray }

    lazy var tsCLI: String? = {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    var bundle: String {
        Tailscale.bundles.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil } ?? Tailscale.bundles[0]
    }

    func icon() -> NSImage { tray.appIcon(bundle) }

    func tsRun(_ args: [String]) -> Data {
        guard let cli = tsCLI else { return Data() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        // The app's binary is the GUI unless told to act as the CLI.
        p.environment = ["TAILSCALE_BE_CLI": "1"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return Data() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }

    // Called off the main thread.
    func state(_ cfg: BarConfig) -> (NSColor?, String) {
        guard let d = (try? JSONSerialization.jsonObject(with: tsRun(["status", "--json"]))) as? [String: Any] else {
            tsStatus = [:]
            return (cfg.muted, "")
        }
        tsStatus = d
        let peers = (d["Peer"] as? [String: [String: Any]] ?? [:]).values
        let exit = peers.first { $0["ExitNode"] as? Bool ?? false }?["HostName"] as? String ?? ""
        if d["BackendState"] as? String != "Running" { return (cfg.muted, "off") }
        return (NSColor.systemGreen, exit.isEmpty ? "" : "↗ \(exit)")
    }

    func menu(in view: NSView, at rect: NSRect, refresh: @escaping () -> Void) {
        let d = tsStatus
        let running = d["BackendState"] as? String == "Running"
        let me = d["Self"] as? [String: Any] ?? [:]
        let ip = (me["TailscaleIPs"] as? [String])?.first ?? ""
        let tailnet = (d["CurrentTailnet"] as? [String: Any])?["Name"] as? String ?? ""
        let peers = Array((d["Peer"] as? [String: [String: Any]] ?? [:]).values)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let head = NSMenuItem(title: running ? "Connected · \(tailnet)" : "Disconnected", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(ActionItem(running ? "Disconnect" : "Connect") {
            _ = self.tsRun([running ? "down" : "up"]); DispatchQueue.main.async(execute: refresh)
        })
        menu.addItem(.separator())
        if !ip.isEmpty {
            menu.addItem(ActionItem("This device: \(me["HostName"] as? String ?? "") (\(ip))") {
                DispatchQueue.main.async { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(ip, forType: .string) }
            })
        }
        let exits = peers.filter { $0["ExitNodeOption"] as? Bool ?? false }
            .sorted { ($0["HostName"] as? String ?? "") < ($1["HostName"] as? String ?? "") }
        let current = peers.first { $0["ExitNode"] as? Bool ?? false }
        let exitMenu = NSMenu()
        exitMenu.autoenablesItems = false
        let none = ActionItem("None") { _ = self.tsRun(["set", "--exit-node="]); DispatchQueue.main.async(execute: refresh) }
        none.state = current == nil ? .on : .off
        exitMenu.addItem(none)
        if !exits.isEmpty { exitMenu.addItem(.separator()) }
        for e in exits {
            let name = e["HostName"] as? String ?? "?"
            let target = (e["TailscaleIPs"] as? [String])?.first ?? name
            let item = ActionItem(name + ((e["Online"] as? Bool ?? false) ? "" : "  (offline)")) {
                _ = self.tsRun(["set", "--exit-node=\(target)"]); DispatchQueue.main.async(execute: refresh)
            }
            item.state = (e["ExitNode"] as? Bool ?? false) ? .on : .off
            exitMenu.addItem(item)
        }
        let exitItem = NSMenuItem(title: "Exit node" + (current.map { ": \($0["HostName"] as? String ?? "")" } ?? ""), action: nil, keyEquivalent: "")
        exitItem.submenu = exitMenu
        menu.addItem(exitItem)
        menu.addItem(.separator())
        menu.addItem(ActionItem("Admin console") { NSWorkspace.shared.open(URL(string: "https://login.tailscale.com/admin/machines")!) })
        menu.addItem(ActionItem("Tailscale's own menu…") { DispatchQueue.main.async { self.tray.pressReal(self.bundle, then: refresh) } })
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: -4), in: view)
    }
}

// "tray sound": the sound output devices, as Sound settings lists them; pick one to play
// through it. Follows changes made elsewhere (Sound settings, plugging in headphones).
final class Sound: TrayPlugin {
    let name = "sound"
    let system = AudioObjectID(kAudioObjectSystemObject)
    lazy var image: NSImage = {
        let i = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Sound output")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)) ?? NSImage(size: NSSize(width: 16, height: 16))
        i.isTemplate = true
        return i
    }()

    func icon() -> NSImage { image }

    func address(_ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    // Devices with an output stream that are not hidden, by name.
    func outputs() -> [(AudioDeviceID, String)] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
            var n: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &n) == noErr, n > 0 else { return nil }
            var hidden = address(kAudioDevicePropertyIsHidden)
            var h: UInt32 = 0
            var hs = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &hidden, 0, nil, &hs, &h) == noErr, h != 0 { return nil }
            var nameAddress = address(kAudioObjectPropertyName)
            var name: Unmanaged<CFString>?
            var ns = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &ns, &name) == noErr,
                  let s = name?.takeRetainedValue() else { return nil }
            return (id, s as String)
        }
    }

    func current() -> AudioDeviceID {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(system, &a, 0, nil, &size, &id)
        return id
    }

    func select(_ id: AudioDeviceID) {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var v = id
        let status = AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &v)
        if status != noErr { log("sound: could not switch output to device \(id): OSStatus \(status)") }
    }

    // The output's own volume, 0 to 1; nil when it has none macOS can set (an audio
    // interface with a hardware knob, a multi-output device).
    func volume(_ id: AudioDeviceID) -> Float? {
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(id, &a), AudioObjectIsPropertySettable(id, &a, &settable) == noErr,
              settable.boolValue else { return nil }
        var v: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    func setVolume(_ id: AudioDeviceID, _ v: Float) {
        var a = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
        var x = Float32(v)
        _ = AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &x)
        // Raising the volume unmutes, as the volume keys do.
        var m = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if v > 0, AudioObjectGetPropertyData(id, &m, 0, nil, &size, &muted) == noErr, muted != 0 {
            var off: UInt32 = 0
            _ = AudioObjectSetPropertyData(id, &m, 0, nil, size, &off)
        }
    }

    func menu(in view: NSView, at rect: NSRect, refresh: @escaping () -> Void) {
        let now = current()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let slider = NSMenuItem()
        if let v = volume(now) {
            slider.view = VolumeSlider(value: v) { self.setVolume(now, $0) }
        } else {
            slider.title = "Volume is set on the device"
            slider.isEnabled = false
        }
        menu.addItem(slider)
        menu.addItem(.separator())
        let head = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for (id, name) in outputs() {
            let item = ActionItem(name) { self.select(id); DispatchQueue.main.async(execute: refresh) }
            item.state = id == now ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Sound Settings…") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
        })
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: -4), in: view)
    }

    func watch(_ changed: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var a = address(selector)
            _ = AudioObjectAddPropertyListenerBlock(system, &a, .main) { _, _ in changed() }
        }
    }
}

// A small volume slider for a menu, between a quiet and a loud speaker. On macOS 26 the menu
// and the slider take the system's Liquid Glass look.
final class VolumeSlider: NSView {
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    let onChange: (Float) -> Void

    init(value: Float, onChange: @escaping (Float) -> Void) {
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        autoresizingMask = [.width]
        func speaker(_ name: String, _ x: CGFloat, _ mask: NSView.AutoresizingMask) {
            let v = NSImageView(frame: NSRect(x: x, y: 6, width: 16, height: 16))
            v.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            v.contentTintColor = .secondaryLabelColor
            v.autoresizingMask = mask
            addSubview(v)
        }
        speaker("speaker.fill", 14, [.maxXMargin])
        speaker("speaker.wave.3.fill", 220 - 14 - 16, [.minXMargin])
        slider.frame = NSRect(x: 36, y: 4, width: 220 - 72, height: 20)
        slider.autoresizingMask = [.width]
        slider.controlSize = .small
        slider.isContinuous = true
        slider.floatValue = value
        slider.target = self
        slider.action = #selector(changed)
        addSubview(slider)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func changed() { onChange(slider.floatValue) }
}

// MARK: The bar

final class Bar: NSObject, NSApplicationDelegate {
    var cfg = BarConfig()
    var tatami = ""
    // One bar per screen. views[0] is on the main screen; monitors[i] is the tatami
    // monitor index that views[i] sits on (0 until the first fetch matches them).
    var panels: [NSPanel] = []
    var views: [BarView] = []
    var monitors: [Int] = []
    var focusedMonitor = 0
    // "pin" lines of tatami.conf: workspace -> "main" or "other", read with the bar's own config.
    var pins: [Int: String] = [:]
    var focusedWindow = 0
    var lastSnapshot: Snapshot?
    var mouseTimer: Timer?
    var mouseMonitor: Any?
    let tray = Tray()
    var pending = false
    var hoverHidden = false
    var fullscreenHidden = false
    var hoverTimer: Timer?
    var barHeight: CGFloat = 32
    var screenTop: CGFloat = 0
    var hup: DispatchSourceSignal?

    func loadConfig() {
        let (c, errors) = BarConfig.load()
        for e in errors { log(e) }
        cfg = c
        let candidates = [cfg.tatami, NSHomeDirectory() + "/.local/bin/tatami",
                          (CommandLine.arguments[0] as NSString).deletingLastPathComponent + "/tatami",
                          "/opt/homebrew/bin/tatami", "/usr/local/bin/tatami"]
        tatami = candidates.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[1]
        pins = Bar.readPins()
        mouseFollow()
        for v in views { v.cfg = cfg; v.needsDisplay = true }
    }

    static func readPins() -> [Int: String] {
        var pins: [Int: String] = [:]
        let path = NSHomeDirectory() + "/.config/tatami/tatami.conf"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return pins }
        for raw in text.components(separatedBy: "\n") {
            let words = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
            guard words.count == 3, words[0] == "pin", words[2] == "main" || words[2] == "other" else { continue }
            let ends = words[1].split(separator: "-").compactMap { Int($0) }
            guard let first = ends.first, let last = ends.last, first <= last else { continue }
            for n in first...last { pins[n] = words[2] }
        }
        return pins
    }

    // MARK: Focus follows mouse

    func mouseFollow() {
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        guard cfg.focusFollowsMouse else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { _ in
            self.mouseTimer?.invalidate()
            self.mouseTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { _ in self.focusUnderMouse() }
        }
    }

    func focusUnderMouse() {
        guard NSEvent.pressedMouseButtons == 0, let primary = NSScreen.screens.first else { return }
        let m = NSEvent.mouseLocation
        // Over a bar: leave focus alone.
        if panels.contains(where: { $0.alphaValue > 0 && NSMouseInRect(m, $0.frame, false) }) { return }
        let point = CGPoint(x: m.x, y: primary.frame.maxY - m.y)
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(point)
            else { continue }
            // The frontmost window under the pointer: focus it if tatami manages it.
            guard let id = w[kCGWindowNumber as String] as? Int, id != focusedWindow, known[id] != nil else { return }
            focusedWindow = id
            DispatchQueue.global().async { _ = self.ask("focus \(id)") }
            return
        }
    }

    // MARK: Workspace menu

    func monitorName(_ index: Int, _ s: Snapshot) -> String {
        let screens = NSScreen.screens
        for (i, screen) in screens.enumerated() where monitor(for: screen, in: s.monitors)?.index == index {
            return i == 0 ? "\(screen.localizedName) (main)" : screen.localizedName
        }
        return "Monitor \(index)"
    }

    func showMenu(_ n: Int, in view: NSView, at rect: NSRect) {
        let s = lastSnapshot
        let menu = NSMenu()
        menu.autoenablesItems = false
        let have = s?.windowsOn[n] ?? []
        menu.addItem(MenuAction.item("Jump to \(n)") { self.run(["workspace \(n)"]) })
        menu.addItem(.separator())
        // Collapse into: every window of n goes to another workspace.
        let into = NSMenuItem(title: "Collapse into", action: nil, keyEquivalent: "")
        let intoMenu = NSMenu()
        for m in 1...max(9, cfg.workspaces) where m != n {
            intoMenu.addItem(MenuAction.item("Workspace \(m)") { self.moveAll(have, to: m) })
        }
        into.submenu = intoMenu
        into.isEnabled = !have.isEmpty
        menu.addItem(into)
        // Move to monitor: the workspace goes over with its number and its windows.
        let toMon = NSMenuItem(title: "Move to monitor", action: nil, keyEquivalent: "")
        let monMenu = NSMenu()
        let here = s?.monitorOf[n]
        for mon in s?.monitors ?? [] where mon.index != here {
            monMenu.addItem(MenuAction.item(monitorName(mon.index, s!)) {
                self.run(["move-workspace \(mon.index) \(n)"])
            })
        }
        toMon.submenu = monMenu
        toMon.isEnabled = monMenu.numberOfItems > 0
        menu.addItem(toMon)
        menu.addItem(.separator())
        let stack = (s?.accordion.contains(n) ?? false) ? "Unstack windows" : "Stack windows"
        let stackItem = MenuAction.item(stack) { self.run(["workspace \(n)", "toggle accordion"]) }
        stackItem.isEnabled = !have.isEmpty
        menu.addItem(stackItem)
        let balance = MenuAction.item("Balance windows") { self.run(["workspace \(n)", "balance"]) }
        balance.isEnabled = !have.isEmpty
        menu.addItem(balance)
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.minY - 4), in: view)
    }

    func run(_ commands: [String]) {
        DispatchQueue.global().async {
            for c in commands { _ = self.ask(c) }
            self.schedule()
        }
    }

    // tatami sends only the focused window, so each one is focused and sent in turn;
    // the target workspace shows at the end.
    func moveAll(_ ids: [Int], to target: Int) {
        var commands: [String] = []
        for id in ids { commands += ["focus \(id)", "send \(target)"] }
        commands.append("workspace \(target)")
        run(commands)
    }

    // The menu bar picks light or dark from what is behind it, not from the system theme.
    // A status item of no width lives in the menu bar and reports the look it has now.
    var probe: NSStatusItem?
    var probeLook: NSKeyValueObservation?
    var menuBarLook: NSAppearance? { probe?.button?.effectiveAppearance }

    func watchMenuBar() {
        guard probe == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: 0)
        probe = item
        probeLook = item.button?.observe(\.effectiveAppearance, options: [.new]) { _, _ in
            DispatchQueue.main.async { self.applyLook() }
        }
    }

    func applyLook() {
        layout()
    }

    func addPanel() {
        let v = BarView()
        v.cfg = cfg
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isMovable = false
        if cfg.native {
            // The menu bar's own translucent material over the wallpaper.
            let fx = NSVisualEffectView()
            fx.material = cfg.material
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.autoresizingMask = [.width, .height]
            v.autoresizingMask = [.width, .height]
            let box = NSView()
            box.addSubview(fx)
            box.addSubview(v)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.contentView = box
        } else {
            p.isOpaque = true
            p.contentView = v
        }
        v.onPick = { n in self.show(n); DispatchQueue.global().async { _ = self.ask("workspace \(n)") } }
        v.onHover = { outside in self.hover(outside) }
        v.onTray = { [weak v] id in if let v = v { self.pressTray(id, in: v) } }
        v.onMenu = { n, view, rect in self.showMenu(n, in: view, at: rect) }
        panels.append(p)
        views.append(v)
        monitors.append(0)
    }

    func redraw(display: Bool = false) {
        for v in views { if display { v.display() } else { v.needsDisplay = true } }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        loadConfig()
        watchMenuBar()
        layout()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in self.layout(); self.updateStatus(); self.updateTray(); self.refresh() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                           object: nil, queue: .main) { _ in self.layout() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                           object: nil, queue: .main) { _ in self.layout() }
        // Light and dark mode: the default colours are the system's dynamic ones.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                                                            object: nil, queue: .main) { _ in self.redraw() }
        signal(SIGHUP, SIG_IGN)
        hup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        hup?.setEventHandler { self.loadConfig(); self.layout(); self.updateStatus(); self.updateTray(); self.refresh() }
        hup?.resume()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in self.tick() }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in self.updateStatus() }
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in self.updateTray() }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in self.schedule() }
        updateStatus()
        updateTray()
        for p in tray.plugins.values { p.watch { self.updateTray() } }
        refresh()
        Thread { self.follow() }.start()
    }

    func layout() {
        let screens = NSScreen.screens
        while views.count < screens.count { addPanel() }
        while views.count > screens.count {
            panels.removeLast().orderOut(nil)
            views.removeLast()
            monitors.removeLast()
        }
        for (i, s) in screens.enumerated() {
            var h = s.frame.maxY - s.visibleFrame.maxY
            if h < 20 { h = 32 }
            if i == 0 { barHeight = h; screenTop = s.frame.maxY }
            let left = s.auxiliaryTopLeftArea?.width ?? s.frame.width * 0.5
            let w = cfg.leftOnly ? left : s.frame.width
            panels[i].setFrame(NSRect(x: s.frame.minX, y: s.frame.maxY - h, width: w, height: h), display: true)
            views[i].leftLimit = left
            views[i].updateBackdrop(for: s)
            let solid = cfg.native && NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            if let fx = panels[i].contentView?.subviews.first as? NSVisualEffectView {
                fx.frame = panels[i].contentView!.bounds
                fx.material = cfg.material
                fx.isHidden = solid
            }
            views[i].frame = panels[i].contentView?.bounds ?? .zero
            views[i].solid = solid
            // Vibrant looks lighten flat colours; the flat menu bar is the plain one.
            if solid {
                let vibrant = menuBarLook?.name
                panels[i].appearance = NSAppearance(named: vibrant == .vibrantLight ? .aqua : vibrant == .vibrantDark ? .darkAqua
                    : (NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) ?? .aqua))
            }
            panels[i].appearance = cfg.native ? menuBarLook : nil
            views[i].needsDisplay = true
            panels[i].orderFrontRegardless()
        }
        apply()
    }

    func apply() {
        let hide = hoverHidden || fullscreenHidden
        for p in panels {
            p.alphaValue = hide ? 0 : 1
            p.ignoresMouseEvents = hide
        }
    }

    /// The pointer is on the top edge of a display, where macOS shows its menu bar.
    func atTopEdge() -> Bool {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.contains { s in
            let f = s.frame
            return m.x >= f.minX && m.x < f.maxX && m.y >= f.maxY - 2 && m.y <= f.maxY
        }
    }

    /// At the top edge the real menu bar shows at once, wherever along the bar the pointer
    /// is, as it does without the bar. Returns whether the bar stepped aside.
    func revealAtTop() -> Bool {
        guard cfg.hoverReveal, !hoverHidden, atTopEdge() else { return false }
        hoverTimer?.invalidate()
        hoverTimer = nil
        hoverHidden = true
        apply()
        return true
    }

    func hover(_ outside: Bool) {
        guard cfg.hoverReveal else { return }
        if revealAtTop() { return }
        if !outside { hoverTimer?.invalidate(); hoverTimer = nil; return }
        if hoverTimer != nil || hoverHidden { return }
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { _ in
            self.hoverTimer = nil
            self.hoverHidden = true
            self.apply()
        }
    }

    func tick() {
        guard hoverHidden else {
            _ = revealAtTop()
            return
        }
        let m = NSEvent.mouseLocation
        let s = NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.screens.first
        let top = s?.frame.maxY ?? screenTop
        if m.y < top - barHeight - 6 {
            hoverHidden = false
            apply()
        }
    }

    func updateTray() {
        let cfg = self.cfg
        DispatchQueue.global().async {
            var found: [String: (NSColor?, String)] = [:]
            for id in cfg.tray { if let p = self.tray.plugins[id] { found[id] = p.state(cfg) } }
            let states = found
            DispatchQueue.main.async {
                let items = cfg.tray.map { id in
                    TrayItem(id: id, icon: self.tray.icon(id), dot: states[id]?.0 ?? nil, text: states[id]?.1 ?? "")
                }
                for v in self.views { v.tray = items; v.needsDisplay = true }
            }
        }
    }

    func pressTray(_ id: String, in view: BarView) {
        if let p = tray.plugins[id] {
            if let r = view.trayRects.first(where: { $0.1 == id })?.0 { p.menu(in: view, at: r) { self.updateTray() } }
            return
        }
        tray.pressReal(id) { self.updateTray() }
    }

    var lastBattery = (-1, false)
    func battery() -> String {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return "" }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let cap = d[kIOPSCurrentCapacityKey] as? Int else { continue }
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            lastBattery = (cap, charging || (d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue && cap >= 100))
            return "\(cap)%"
        }
        return ""
    }

    func updateStatus() {
        let f = DateFormatter()
        f.dateFormat = cfg.clockFormat
        let b = battery()
        let status = cfg.clockFormat.isEmpty ? "" : f.string(from: Date())
        for v in views {
            v.battery = b; v.batteryLevel = lastBattery.0; v.batteryCharging = lastBattery.1
            v.status = status; v.needsDisplay = true
        }
    }

    // tatami's control socket, the one "tatami <command>" uses: the request goes out, the
    // reply comes back until the socket closes. A few milliseconds, against tens of
    // milliseconds to start a process, and nothing runs on the main thread.
    static let socketPath = "/tmp/tatami-\(getuid()).sock"

    func connect(_ request: String, follow: Bool) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        let tvSize = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, tvSize)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, tvSize)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(Bar.socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in path.prefix(buf.count - 1).enumerated() { buf[i] = b }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bytes = Array(request.utf8)
        if connected != 0 || write(fd, bytes, bytes.count) != bytes.count { close(fd); return nil }
        if follow {
            var forever = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &forever, tvSize)
        }
        return fd
    }

    func ask(_ request: String) -> Data? {
        guard let fd = connect(request, follow: false) else { return nil }
        defer { close(fd) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        if data.isEmpty || data.starts(with: Array("error".utf8)) { return nil }
        return data
    }

    func json(_ request: String) -> [String: Any]? {
        guard let d = ask(request) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    // Follows "events --json" on the socket and redraws on every event; reconnects if
    // tatami goes away.
    func follow() {
        while true {
            if let fd = connect("events --json", follow: true) {
                schedule()
                var buffer = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n <= 0 { break }
                    buffer.append(buf, count: n)
                    var events: [[String: Any]] = []
                    while let nl = buffer.firstIndex(of: 0x0a) {
                        let line = buffer.subdata(in: buffer.startIndex..<nl)
                        buffer = buffer.subdata(in: (nl + 1)..<buffer.endIndex)
                        if let e = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { events.append(e) }
                    }
                    if events.isEmpty { continue }
                    DispatchQueue.main.async { for e in events { self.handle(e) } }
                    schedule()
                }
                close(fd)
            }
            schedule()
            usleep(500_000)
        }
    }

    // One fetch at a time, off the main thread; events that arrive during a fetch are
    // folded into the next one, so a burst of them costs two fetches, not one each.
    let fetchQueue = DispatchQueue(label: "tatami-bar.fetch", qos: .userInteractive)

    // A fetch that started before the last instant highlight may answer with the old
    // workspace; drawing it would make the highlight jump back and forth. Such a
    // snapshot is dropped and asked again.
    var fetchGeneration = 0
    var shownGeneration = -1

    func schedule() {
        DispatchQueue.main.async {
            if self.pending { return }
            self.pending = true
            self.fetchQueue.async {
                var gen = 0
                DispatchQueue.main.sync { self.pending = false; self.fetchGeneration += 1; gen = self.fetchGeneration }
                let snapshot = self.fetch()
                DispatchQueue.main.async {
                    if gen <= self.shownGeneration { self.schedule(); return }
                    self.render(snapshot)
                }
            }
        }
    }

    func refresh() { schedule() }

    // Draw the new workspace at once from the event itself; the fetch fills in the rest.
    // A focus change is drawn from the windows the last fetch saw, before tatami has
    // finished moving focus and can answer a query.
    func handle(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "workspace_changed":
            if let n = event["workspace"] as? Int { show(n) }
        case "focus_changed":
            guard let id = event["window"] as? Int, let w = known[id] else { return }
            for (i, v) in views.enumerated() where monitors[i] == focusedMonitor || monitors[i] == 0 { v.title = w.title }
            fullscreenHidden = w.fullscreen
            apply()
            redraw(display: true)
        case "view_changed":
            // A window going into or out of fullscreen, among others: ask at once
            // rather than at the next poll, so the bar is not drawn over a fullscreen video.
            schedule()
        default:
            break
        }
    }

    // The workspace now shows on the monitor in use: mark it on that monitor's bar at once.
    func show(_ n: Int) {
        for (i, v) in views.enumerated() where monitors[i] == focusedMonitor || monitors[i] == 0 {
            // Keep each pill as it is (icons, title, empty or not) and move only the highlight.
            var list = v.workspaces.map {
                Workspace(index: $0.index, focused: $0.index == n, label: $0.label, windows: $0.windows, icons: $0.icons)
            }
            if !list.contains(where: { $0.index == n }) {
                list.append(Workspace(index: n, focused: true, label: "", windows: 0))
                list.sort { $0.index < $1.index }
            }
            if list.map({ $0.focused }) != v.workspaces.map({ $0.focused }) { v.crossfade() }
            v.workspaces = list
            v.display()
        }
        shownGeneration = fetchGeneration
    }

    struct Shown {
        var title: String; var fullscreen: Bool; var app: String = ""
        var raw = ""; var bundle = ""; var small = false   // small: a helper window like Granola's nub
    }
    struct Monitor { var index: Int; var x: Int; var w: Int; var workspace: Int; var focused: Bool }
    struct Snapshot {
        var workspaces: [Workspace]; var title: String; var fullscreen: Bool; var windows: [Int: Shown]
        var monitors: [Monitor]; var windowsOn: [Int: [Int]] = [:]; var accordion: Set<Int> = []; var focused = 0
        var monitorOf: [Int: Int] = [:]
    }

    // The icons of a workspace's apps, and the title of its window (the focused one if it
    // is there) when they are all one app. Tiny helper windows don't count.
    func appLabel(_ workspace: Int, _ s: Snapshot) -> (String, [String]) {
        guard cfg.appNames else { return ("", []) }
        let ids = (s.windowsOn[workspace] ?? []).filter { !(s.windows[$0]?.small ?? true) }
        var bundles: [String] = []
        for id in ids { if let b = s.windows[id]?.bundle, !b.isEmpty, !bundles.contains(b) { bundles.append(b) } }
        if bundles.count > 1 { return ("", Array(bundles.prefix(5))) }
        guard let id = ids.contains(s.focused) ? s.focused : ids.first, let w = s.windows[id] else { return ("", bundles) }
        return (w.raw.isEmpty ? w.app : w.raw, bundles)
    }

    // tatami's frames are top-left based and AppKit's bottom-left, but the left edge and
    // the width of a display are the same in both, which is enough to tell them apart.
    func monitor(for screen: NSScreen, in list: [Monitor]) -> Monitor? {
        let x = Int(screen.frame.minX), w = Int(screen.frame.width)
        return list.min { abs($0.x - x) + abs($0.w - w) < abs($1.x - x) + abs($1.w - w) }
    }
    var known: [Int: Shown] = [:]

    func fetch() -> Snapshot? {
        guard let ws = json("query workspaces --json")?["workspaces"] as? [[String: Any]] else { return nil }
        let workspaces = ws.map {
            Workspace(index: $0["index"] as? Int ?? 0, focused: $0["focused"] as? Bool ?? false,
                      label: $0["label"] as? String ?? "", windows: $0["windows"] as? Int ?? 0)
        }.sorted { $0.index < $1.index }
        var monitorOf: [Int: Int] = [:]
        for w in ws { if let i = w["index"] as? Int, let m = w["monitor"] as? Int { monitorOf[i] = m } }
        var accordion: Set<Int> = []
        for w in ws where w["accordion"] as? Bool ?? false { if let i = w["index"] as? Int { accordion.insert(i) } }
        var windowsOn: [Int: [Int]] = [:]
        var focusedId = 0
        var title = ""
        var fullscreen = false
        var shown: [Int: Shown] = [:]
        for w in json("query windows --json")?["windows"] as? [[String: Any]] ?? [] {
            let app = w["app"] as? String ?? ""
            let t = w["title"] as? String ?? ""
            var one = Shown(title: t.isEmpty ? app : (t.contains(app) ? t : "\(app) — \(t)"),
                            fullscreen: w["fullscreen"] as? Bool ?? false)
            one.app = app
            one.raw = t
            one.bundle = w["bundle"] as? String ?? ""
            let f = w["frame"] as? [String: Any] ?? [:]
            one.small = (f["w"] as? Int ?? 0) < 120 || (f["h"] as? Int ?? 0) < 120 || (w["minimized"] as? Bool ?? false)
            if let id = w["id"] as? Int {
                shown[id] = one
                if let ws = w["workspace"] as? Int { windowsOn[ws, default: []].append(id) }
                if w["focused"] as? Bool ?? false { focusedId = id }
            }
            if w["focused"] as? Bool ?? false { title = one.title; fullscreen = one.fullscreen }
        }
        var monitors: [Monitor] = []
        for m in json("query monitors --json")?["monitors"] as? [[String: Any]] ?? [] {
            let f = m["frame"] as? [String: Any] ?? [:]
            monitors.append(Monitor(index: m["index"] as? Int ?? 0, x: f["x"] as? Int ?? 0, w: f["w"] as? Int ?? 0,
                                    workspace: m["workspace"] as? Int ?? 0, focused: m["focused"] as? Bool ?? false))
        }
        return Snapshot(workspaces: workspaces, title: title, fullscreen: fullscreen, windows: shown,
                        monitors: monitors, windowsOn: windowsOn, accordion: accordion, focused: focusedId,
                        monitorOf: monitorOf)
    }

    func render(_ snapshot: Snapshot?) {
        guard let s = snapshot else {
            for v in views { v.workspaces = []; v.title = "tatami is not running" }
            fullscreenHidden = false
            apply()
            redraw()
            return
        }
        known = s.windows
        lastSnapshot = s
        focusedWindow = s.focused
        focusedMonitor = s.monitors.first { $0.focused }?.index ?? 0
        let screens = NSScreen.screens
        for (i, v) in views.enumerated() {
            // Each bar fills in the workspace its own display shows; the focused window's
            // title goes on the bar of the display in use.
            let m = i < screens.count ? monitor(for: screens[i], in: s.monitors) : nil
            monitors[i] = m?.index ?? 0
            var list = s.workspaces.map { ws -> Workspace in
                let (title, icons) = appLabel(ws.index, s)
                return Workspace(index: ws.index, focused: m != nil ? ws.index == m!.workspace : ws.focused,
                                 label: ws.label.isEmpty ? title : ws.label, windows: ws.windows, icons: icons)
            }
            for n in stride(from: 1, through: cfg.workspaces, by: 1) where !list.contains(where: { $0.index == n }) {
                list.append(Workspace(index: n, focused: false, label: "", windows: 0))
            }
            // With more than one display, a bar lists the workspaces of its own display:
            // pinned ones by their pin (main is the first screen), the rest where tatami has them.
            if screens.count > 1, let mon = m {
                let side = i == 0 ? "main" : "other"
                list = list.filter { w in
                    // Where tatami has it (a moved workspace too), else where its pin says.
                    if let where_ = s.monitorOf[w.index] { return where_ == mon.index }
                    if let pin = pins[w.index] { return pin == side }
                    return false
                }
            }
            let next = list.sorted { $0.index < $1.index }
            let key = { (l: [Workspace]) in l.map { "\($0.index)|\($0.focused)|\($0.label)|\($0.icons)|\($0.windows == 0)" } }
            if key(next) == key(v.workspaces) && v.title == ((m == nil || m!.focused) ? s.title : "") { continue }
            if next.map({ $0.focused }) != v.workspaces.map({ $0.focused }) { v.crossfade() }
            v.workspaces = next
            v.title = (m == nil || m!.focused) ? s.title : ""
        }
        fullscreenHidden = s.fullscreen
        apply()
        redraw(display: true)
    }
}

if CommandLine.arguments.count > 1 {
    switch CommandLine.arguments[1] {
    case "check":
        let (_, errors) = BarConfig.load()
        for e in errors { print(e) }
        print(errors.isEmpty ? "\(BarConfig.path): ok" : "\(errors.count) error(s); those lines are skipped")
        exit(errors.isEmpty ? 0 : 1)
    default:
        print("usage: tatami-bar [check]\n  reads \(BarConfig.path); kill -HUP reloads it")
        exit(CommandLine.arguments[1] == "help" || CommandLine.arguments[1] == "--help" ? 0 : 2)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let bar = Bar()
app.delegate = bar
app.run()
