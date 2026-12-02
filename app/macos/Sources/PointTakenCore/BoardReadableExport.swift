import Foundation

/// A presentation-only view of selected pages. No archive is rewritten to format a handoff.
public struct BoardReadablePage {
    public var images: [URL]
    public var contextIDs: [String]
    public var marks: [BoardMarkEvidence]
    public init(images: [URL], contextIDs: [String], marks: [BoardMarkEvidence]) {
        self.images = images; self.contextIDs = contextIDs; self.marks = marks
    }
}

public enum BoardReadableExport {
    public static func text(pages: [BoardReadablePage], transcript: String, evidence: BoardEvidence?, terminal: Bool = false) -> String {
        let images = pages.flatMap(\.images)
        guard let evidence else { return BoardExport.text(transcript: transcript, images: images, terminal: terminal) }
        let count = Set(pages.flatMap(\.marks).map(\.number)).count
        var sections = ["# 界面反馈（\(images.count) 图 · \(count) 标记）"]
        let segments = evidence.speech.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
            .sorted { $0.start < $1.start }

        if !transcript.isEmpty {
            let body = segments.isEmpty ? transcript : segments.map(\.text).joined(separator: "\n")
            sections.append("## 完整转写\n\n" + (transcript == segments.map(\.text).joined() || transcript == segments.map(\.text).joined(separator: " ") ? body : transcript))
        }
        var imageIndex = 1
        for page in pages {
            let names = page.images.indices.map { "图\(imageIndex + $0)" }
            let name = names.isEmpty ? "未附图片" : names.joined(separator: "、")
            let visits = evidence.visits.filter { page.contextIDs.contains($0.pageID) }
            let contexts = unique(visits.map { context($0) })
            let caption = contexts.isEmpty ? "" : " · " + inline(contexts.joined(separator: " / "))
            var lines = ["### \(name)\(caption)"]
            if terminal {
                lines += [""] + zip(names, page.images).map { "\($0)：\($1.path)" }
            }
            if !page.marks.isEmpty {
                let pageApp = contexts.count == 1 ? visits.first?.app : nil
                let pageWindow = contexts.count == 1 ? visits.first?.title : nil
                let hasTarget = page.marks.contains { !($0.target?.summary(omittingApp: pageApp, omittingWindow: pageWindow) ?? "").isEmpty }
                let around = evidence.said(about: page.marks, onPage: page.contextIDs)
                if hasTarget {
                    lines += ["", "| 标记 | 界面元素 | 说明 / 语音 |", "| --- | --- | --- |"]
                } else {
                    lines += ["", "| 标记 | 说明 / 语音 |", "| --- | --- |"]
                }
                for mark in page.marks {
                    let quote = quotes(around[mark.number] ?? [])
                    let said: String
                    if let note = mark.writtenNote { said = note + (quote.map { "（\($0)）" } ?? "") }
                    else { said = quote ?? "—" }
                    if hasTarget {
                        let element = mark.target?.summary(omittingApp: pageApp, omittingWindow: pageWindow) ?? ""
                        lines.append("| \(mark.number) | \(element.isEmpty ? "—" : cell(element)) | \(cell(said)) |")
                    } else {
                        lines.append("| \(mark.number) | \(cell(said)) |")
                    }
                }
            } else { lines += ["", "手动保留的截图，没有标记。"] }
            sections.append(lines.joined(separator: "\n"))
            imageIndex += page.images.count
        }
        return sections.joined(separator: "\n\n")
    }

    /// Marks the AI would get with nothing to go on: no written note and nothing said around them on their page.
    public static func unexplained(_ marks: [BoardMarkEvidence], onPage pageIDs: [String], evidence: BoardEvidence?) -> [BoardMarkEvidence] {
        let around = evidence?.said(about: marks, onPage: pageIDs) ?? [:]
        return marks.filter { $0.writtenNote == nil && (around[$0.number] ?? []).isEmpty }
    }
    /// The sentences as quotes in one table cell: up to three, then how many more the full transcript has.
    private static func quotes(_ said: [BoardSpeechSegment]) -> String? {
        guard !said.isEmpty else { return nil }
        let shown = said.prefix(3).map { excerpt($0.text) }.joined(separator: " ")
        return said.count > 3 ? shown + "（另有 \(said.count - 3) 句，见全文）" : shown
    }
    private static func span(_ start: Double, _ end: Double) -> String {
        BoardEvidence.stamp(start) + "–" + BoardEvidence.stamp(max(start, end))
    }
    private static func range(_ start: BoardMoment, _ end: BoardMoment) -> String {
        if let a = start.audio, let b = end.audio { return span(a, b) }
        return "会话 " + span(start.elapsed, end.elapsed)
    }
    private static func context(_ visit: BoardVisit) -> String {
        let parts = [visit.app, visit.title].filter { !$0.isEmpty }
        return parts.isEmpty ? "标题不可用" : parts.joined(separator: " · ")
    }
    private static func unique(_ strings: [String]) -> [String] {
        var seen: Set<String> = []
        return strings.filter { seen.insert($0).inserted }
    }
    private static func excerpt(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return "“" + String(text.prefix(64)) + (text.count > 64 ? "…" : "") + "”"
    }
    private static func inline(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "_", with: "\\_").replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "`", with: "\\`")
    }
    private static func cell(_ text: String) -> String { inline(text).replacingOccurrences(of: "|", with: "\\|") }
}
