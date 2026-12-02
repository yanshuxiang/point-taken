import ApplicationServices
import CoreGraphics
import Foundation
import PointTakenCore

/// Captures macOS Accessibility metadata for UI elements underneath a drawn mark on a dedicated background queue.
enum BoardAccessibility {
    private static let axTimeoutSeconds: Float = 0.2
    private static let markBudgetSeconds: TimeInterval = 0.55
    private static let queue = DispatchQueue(label: "pointtaken.accessibility", qos: .userInitiated)
    private static var prewarmedPIDs: Set<pid_t> = []
    private static let hoverLock = NSLock()
    private static var pendingHover: (point: CGPoint, bounds: CGRect, completion: ([HoverCandidate]) -> Void)?
    private static var hoverInFlight = false

    struct HoverCandidate {
        let target: BoardMarkTarget
        let frame: CGRect
        let shortLabel: String
    }

    /// Resets per-session prewarm state when a recording session starts or ends.
    static func resetSession() {
        hoverLock.lock()
        pendingHover = nil
        hoverLock.unlock()
        queue.async { prewarmedPIDs.removeAll() }
    }

    /// Coalesced hover query returning the element stack from innermost leaf to outer containers under `point`.
    static func hoverChain(at point: CGPoint, in displayBounds: CGRect, completion: @escaping ([HoverCandidate]) -> Void) {
        guard AXIsProcessTrusted() else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        hoverLock.lock()
        pendingHover = (point, displayBounds, completion)
        let shouldLaunch = !hoverInFlight
        if shouldLaunch { hoverInFlight = true }
        hoverLock.unlock()
        guard shouldLaunch else { return }
        queue.async { drainHoverQueue() }
    }

    private static func drainHoverQueue() {
        while true {
            hoverLock.lock()
            let next = pendingHover
            pendingHover = nil
            if next == nil {
                hoverInFlight = false
                hoverLock.unlock()
                return
            }
            hoverLock.unlock()
            guard let job = next else { return }
            let chain = queryHoverChainSync(at: job.point, in: job.bounds)
            DispatchQueue.main.async { job.completion(chain) }
        }
    }

    /// Best-effort prewarm of Electron/Chromium Accessibility tree for `pid` before the first stroke.
    static func prewarm(pid: pid_t?) {
        guard let pid, pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else { return }
        queue.async {
            _ = ensurePrewarmed(pid)
        }
    }

    /// Queries the topmost non-PointTaken window and semantic Accessibility elements within `stroke` asynchronously.
    /// `displayBounds` must be in global top-left Quartz coordinates (matching `CGDisplayBounds`).
    static func capture(for stroke: [[Double]], in displayBounds: CGRect, completion: @escaping (BoardMarkTarget?, [CGRect]) -> Void) {
        guard AXIsProcessTrusted(), let rect = strokeBounds(of: stroke, in: displayBounds) else {
            DispatchQueue.main.async { completion(nil, []) }
            return
        }
        hoverLock.lock()
        pendingHover = nil
        hoverLock.unlock()
        queue.async {
            let result = querySync(rect: rect, displayBounds: displayBounds)
            DispatchQueue.main.async { completion(result.target, result.frames) }
        }
    }

    private static func ensurePrewarmed(_ pid: pid_t) -> Bool {
        guard !prewarmedPIDs.contains(pid) else { return false }
        prewarmedPIDs.insert(pid)
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, axTimeoutSeconds)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return true
    }

    private static func querySync(rect: CGRect, displayBounds: CGRect) -> (target: BoardMarkTarget?, frames: [CGRect]) {
        let deadline = Date().addingTimeInterval(markBudgetSeconds)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let windowHit = frontWindow(at: center) else { return (nil, []) }

        let appEl = AXUIElementCreateApplication(windowHit.pid)
        AXUIElementSetMessagingTimeout(appEl, axTimeoutSeconds)
        let justWoke = ensurePrewarmed(windowHit.pid)

        var points: [CGPoint] = [center]
        let isRegion = rect.width >= 48 || rect.height >= 48
        if isRegion {
            let dx = rect.width * 0.25
            let dy = rect.height * 0.25
            points.append(contentsOf: [
                CGPoint(x: rect.minX + dx, y: rect.minY + dy),
                CGPoint(x: rect.maxX - dx, y: rect.minY + dy),
                CGPoint(x: rect.minX + dx, y: rect.maxY - dy),
                CGPoint(x: rect.maxX - dx, y: rect.maxY - dy),
            ])
        }

        var uniqueElements: [AXUIElement] = []
        var firstHit: AXUIElement?
        for (idx, pt) in points.enumerated() {
            if Date() >= deadline { break }
            if idx > 0, frontWindow(at: pt)?.pid != windowHit.pid { continue }

            guard var hit = copyElement(appEl, at: pt) else { continue }
            let role = stringAttr(hit, kAXRoleAttribute)
            if idx == 0, (justWoke || role == "AXScrollArea" || role == "AXWebArea"), Date().addingTimeInterval(0.13) < deadline {
                usleep(120_000)
                if let retry = copyElement(appEl, at: pt) { hit = retry }
            }
            if firstHit == nil { firstHit = hit }

            let chosen = bestSemanticElement(startingFrom: hit)
            if !uniqueElements.contains(where: { CFEqual($0, chosen) }) {
                uniqueElements.append(chosen)
                if uniqueElements.count >= 5 { break }
            }
        }

        guard !uniqueElements.isEmpty else {
            return (BoardMarkTarget(app: windowHit.app, window: windowHit.title), [])
        }

        let extracted = uniqueElements.map { extractInfo(from: $0) }
        let url = extracted.compactMap(\.url).first ?? firstHit.flatMap { findURL(from: $0) }

        let semantic = extracted.filter { !$0.isGenericContainer }
        let frames: [CGRect] = semantic.compactMap { info in
            guard let f = info.frame,
                  f.width < displayBounds.width * 0.85,
                  f.height < displayBounds.height * 0.85 else { return nil }
            return f
        }
        let chosenList = semantic.isEmpty ? extracted : semantic
        if chosenList.count == 1, let only = chosenList.first {
            return (BoardMarkTarget(
                app: windowHit.app,
                window: windowHit.title,
                role: only.role,
                title: only.title,
                identifier: only.identifier,
                value: only.value,
                url: url
            ), frames)
        }

        var items: [String] = []
        var seenItems: Set<String> = []
        for info in chosenList {
            let line = info.compactItem
            guard !line.isEmpty, seenItems.insert(line).inserted else { continue }
            items.append(line)
        }
        return (BoardMarkTarget(app: windowHit.app, window: windowHit.title, url: url, items: items.isEmpty ? nil : items), frames)
    }

    private static func queryHoverChainSync(at point: CGPoint, in displayBounds: CGRect) -> [HoverCandidate] {
        guard let windowHit = frontWindow(at: point) else { return [] }
        let appEl = AXUIElementCreateApplication(windowHit.pid)
        AXUIElementSetMessagingTimeout(appEl, axTimeoutSeconds)
        _ = ensurePrewarmed(windowHit.pid)
        guard let leaf = copyElement(appEl, at: point) else { return [] }

        var candidates: [HoverCandidate] = []
        var seenElements: [AXUIElement] = []
        var current: AXUIElement? = leaf
        for _ in 0..<6 {
            guard let el = current else { break }
            if !seenElements.contains(where: { CFEqual($0, el) }) {
                seenElements.append(el)
                let info = extractInfo(from: el)
                if let frame = info.frame,
                   frame.width >= 8, frame.height >= 8,
                   frame.width < displayBounds.width * 0.88,
                   frame.height < displayBounds.height * 0.88 {
                    let target = BoardMarkTarget(
                        app: windowHit.app,
                        window: windowHit.title,
                        role: info.role,
                        title: info.title,
                        identifier: info.identifier,
                        value: info.value,
                        url: info.url
                    )
                    let label = info.compactItem
                    if !label.isEmpty {
                        candidates.append(HoverCandidate(target: target, frame: frame, shortLabel: label))
                    }
                }
            }
            current = elementAttr(el, kAXParentAttribute)
        }
        return candidates
    }

    private struct ElementInfo {
        let role: String?
        let title: String?
        let identifier: String?
        let value: String?
        let url: String?
        let frame: CGRect?

        var isGenericContainer: Bool {
            let generic: Set<String> = ["AXScrollArea", "AXWebArea", "AXGroup", "AXWindow"]
            return generic.contains(role ?? "") && title == nil && identifier == nil && value == nil
        }

        var compactItem: String {
            var parts: [String] = []
            if let role, !role.isEmpty {
                parts.append(role.hasPrefix("AX") ? String(role.dropFirst(2)) : role)
            }
            if let title, !title.isEmpty { parts.append("「\(clip(title, 30))」") }
            else if let value, !value.isEmpty { parts.append("「\(clip(value, 30))」") }
            if let identifier, !identifier.isEmpty { parts.append("#\(clip(identifier, 24))") }
            return parts.joined(separator: " · ")
        }

        private func clip(_ text: String, _ limit: Int) -> String {
            let oneLine = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard oneLine.count > limit else { return oneLine }
            return String(oneLine.prefix(limit)) + "…"
        }
    }

    private struct WindowHit {
        let pid: pid_t
        let app: String?
        let title: String?
    }

    private static func copyElement(_ appEl: AXUIElement, at pt: CGPoint) -> AXUIElement? {
        var raw: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appEl, Float(pt.x), Float(pt.y), &raw) == .success, let raw else { return nil }
        AXUIElementSetMessagingTimeout(raw, axTimeoutSeconds)
        return raw
    }

    private static func extractInfo(from el: AXUIElement) -> ElementInfo {
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        let role = stringAttr(el, kAXRoleAttribute)
        let subrole = stringAttr(el, kAXSubroleAttribute)
        let frame = elementFrame(el)
        let isSecure = role == "AXSecureTextField" || subrole == kAXSecureTextFieldSubrole || subrole == "AXSecureTextField"
        if isSecure {
            return ElementInfo(role: "AXSecureTextField", title: nonEmpty(stringAttr(el, kAXTitleAttribute)),
                               identifier: nonEmpty(stringAttr(el, kAXIdentifierAttribute)), value: nil, url: nil, frame: frame)
        }
        let title = nonEmpty(stringAttr(el, kAXTitleAttribute)) ?? nonEmpty(stringAttr(el, kAXDescriptionAttribute))
        let identifier = nonEmpty(stringAttr(el, kAXIdentifierAttribute))
        let value = (role != nil) ? nonEmpty(valueString(el)) : nil
        let url = findURL(from: el)
        return ElementInfo(role: role, title: title, identifier: identifier, value: value, url: url, frame: frame)
    }

    private static func elementFrame(_ el: AXUIElement) -> CGRect? {
        var posRaw: CFTypeRef?
        var sizeRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRaw) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRaw) == .success,
              let posRaw, let sizeRaw,
              CFGetTypeID(posRaw) == AXValueGetTypeID(),
              CFGetTypeID(sizeRaw) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(posRaw, to: AXValue.self), .cgPoint, &pt),
              AXValueGetValue(unsafeBitCast(sizeRaw, to: AXValue.self), .cgSize, &sz),
              sz.width > 2, sz.height > 2 else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private static func strokeBounds(of stroke: [[Double]], in bounds: CGRect) -> CGRect? {
        let pts = stroke.filter { $0.count == 2 && $0[0].isFinite && $0[1].isFinite }
        guard let first = pts.first else { return nil }
        var minX = first[0], maxX = first[0], minY = first[1], maxY = first[1]
        for p in pts.dropFirst() {
            minX = min(minX, p[0]); maxX = max(maxX, p[0])
            minY = min(minY, p[1]); maxY = max(maxY, p[1])
        }
        return CGRect(
            x: bounds.minX + minX * bounds.width,
            y: bounds.minY + minY * bounds.height,
            width: max(1, (maxX - minX) * bounds.width),
            height: max(1, (maxY - minY) * bounds.height)
        )
    }

    private static func frontWindow(at point: CGPoint) -> WindowHit? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }

        var fallback: WindowHit?
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != selfPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.contains(point) else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let app = nonEmpty(info[kCGWindowOwnerName as String] as? String)
            let title = nonEmpty(info[kCGWindowName as String] as? String)
            let hit = WindowHit(pid: pid, app: app, title: title)
            if layer == 0 { return hit }
            if fallback == nil { fallback = hit }
        }
        return fallback
    }

    /// Walks up at most two parents when the hit leaf is a generic text/image inside a clickable control.
    private static func bestSemanticElement(startingFrom element: AXUIElement) -> AXUIElement {
        let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXGroup"]
        let controlRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab", "AXTextField", "AXTextArea", "AXPopUpButton"]
        var current = element
        for _ in 0..<2 {
            AXUIElementSetMessagingTimeout(current, axTimeoutSeconds)
            let role = stringAttr(current, kAXRoleAttribute) ?? ""
            let subrole = stringAttr(current, kAXSubroleAttribute) ?? ""
            if role == "AXSecureTextField" || subrole == kAXSecureTextFieldSubrole || subrole == "AXSecureTextField" {
                return current
            }
            let hasLabel = nonEmpty(stringAttr(current, kAXTitleAttribute)) != nil
                || nonEmpty(stringAttr(current, kAXDescriptionAttribute)) != nil
                || nonEmpty(stringAttr(current, kAXIdentifierAttribute)) != nil
            if controlRoles.contains(role) || (!leafRoles.contains(role) && hasLabel) { return current }
            guard let parent = elementAttr(current, kAXParentAttribute) else { break }
            current = parent
        }
        return element
    }

    private static func findURL(from element: AXUIElement) -> String? {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let node = current else { break }
            AXUIElementSetMessagingTimeout(node, axTimeoutSeconds)
            if let url = urlAttr(node, kAXURLAttribute) ?? urlAttr(node, kAXDocumentAttribute) {
                return url
            }
            current = elementAttr(node, kAXParentAttribute)
        }
        return nil
    }

    private static func elementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success else { return nil }
        return raw as? String
    }

    private static func valueString(_ el: AXUIElement) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &raw) == .success else { return nil }
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    private static func urlAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success else { return nil }
        let str: String?
        if let url = raw as? URL { str = url.absoluteString }
        else if let s = raw as? String, s.contains("://") { str = s }
        else { str = nil }
        guard let str, !str.lowercased().hasPrefix("data:") else { return nil }
        if var comps = URLComponents(string: str) {
            comps.user = nil
            comps.password = nil
            comps.query = nil
            comps.fragment = nil
            return comps.string ?? str
        }
        return str
    }

    private static func nonEmpty(_ s: String?) -> String? {
        let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
