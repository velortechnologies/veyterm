import AVFoundation
import ImageIO
import SwiftUI

enum MarkdownBlock {
  case text(String)
  case heading(String, Int)
  case code(String, String)
  case table([[String]])
  case tool(String)
  case quote(String)
}
func tableCells(_ line: String) -> [String] {
  var s = line.trimmingCharacters(in: .whitespaces)
  if s.hasPrefix("|") { s.removeFirst() }
  if s.hasSuffix("|") { s.removeLast() }
  // Honor escaped pipes instead of creating extra columns.
  return s.replacingOccurrences(of: "\\|", with: "\u{1F}").components(separatedBy: "|")
    .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{1F}", with: "|") }
}
func blocks(_ text: String) -> [MarkdownBlock] {
  let lines = text.components(separatedBy: "\n")
  var result: [MarkdownBlock] = []
  var i = 0
  while i < lines.count {
    let line = lines[i]
    if line.trimmingCharacters(in: .whitespaces).isEmpty {
      i += 1
      continue
    }
    if line.hasPrefix("```") {
      let language = String(line.dropFirst(3))
      i += 1
      var code: [String] = []
      while i < lines.count && !lines[i].hasPrefix("```") {
        code.append(lines[i])
        i += 1
      }
      if i < lines.count { i += 1 }
      result.append(.code(code.joined(separator: "\n"), language))
      continue
    }
    if i + 1 < lines.count && line.contains("|") {
      let divider = tableCells(lines[i + 1])
      if !divider.isEmpty
        && divider.allSatisfy({ cell in
          let s = cell.replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces)
          return s.count >= 3 && s.allSatisfy { $0 == "-" }
        })
      {
        var rows = [tableCells(line)]
        i += 2
        while i < lines.count && lines[i].contains("|") && !lines[i].isEmpty {
          rows.append(tableCells(lines[i]))
          i += 1
        }
        result.append(.table(rows))
        continue
      }
    }
    if line.hasPrefix("#") {
      let n = line.prefix(while: { $0 == "#" }).count
      if n <= 6 && line.dropFirst(n).hasPrefix(" ") {
        result.append(.heading(String(line.dropFirst(n + 1)), n))
        i += 1
        continue
      }
    }
    if line.hasPrefix("⚙ ") {
      var tool = [line]
      i += 1
      while i < lines.count && !lines[i].isEmpty {
        tool.append(lines[i])
        i += 1
      }
      result.append(.tool(tool.joined(separator: "\n")))
      continue
    }
    if line.hasPrefix("> ") {
      result.append(.quote(String(line.dropFirst(2))))
      i += 1
      continue
    }
    result.append(.text(line))
    i += 1
  }
  return result
}
func inline(_ text: String) -> AttributedString {
  var value =
    (try? AttributedString(
      markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
    ?? AttributedString(text)
  // Prevent arbitrary schemes from Markdown; plain HTTP URLs are clickable too.
  for run in value.runs {
    if let link = run.link, !["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
      value[run.range].link = nil
    }
  }
  let plain = String(value.characters)
  if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
    for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
      guard let range = Range(match.range, in: plain),
        let lower = AttributedString.Index(range.lowerBound, within: value),
        let upper = AttributedString.Index(range.upperBound, within: value), let url = match.url,
        ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
      else { continue }
      value[lower..<upper].link = url
    }
  }
  return value
}
struct MessageView: View {
  @EnvironmentObject var c: Client
  let row: Obj
  var body: some View {
    let d = row["data"] as? Obj ?? [:]
    let text = d.str("text")
    VStack(alignment: .leading, spacing: 8) {
      if row.str("type") == "tool_call" {
        let tool = d.str("displayText")
        DisclosureGroup(isExpanded: expandedBinding(d)) {
          Text(tool).font(.footnote.monospaced()).textSelection(.enabled)
        } label: {
          Label(d.str("name").isEmpty ? "Tool" : d.str("name"), systemImage: "terminal").font(
            .caption.monospaced())
        }
      } else if d.str("role") == "user" {
        Text(text).textSelection(.enabled).padding(13).background(
          mint.opacity(0.13), in: .rect(cornerRadius: 16)
        )
        .frame(maxWidth: .infinity, alignment: .trailing)
      } else if d.str("role") == "assistant" {
        if !text.isEmpty { Response(text: text) }
      }
      if let sources = d["media"] as? [String], !sources.isEmpty {
        ForEach(c.state.rows("media").filter { sources.contains($0.str("source")) }, id: \.source) {
          file in
          if let url = c.downloaded[file.source], url.isSound {
            SoundBar(url: url, audio: c.audio)
          } else {
            InlineFile(file: file)
          }
        }
      }
    }
  }
  @State var expanded: Bool?
  func expandedBinding(_ d: Obj) -> Binding<Bool> {
    Binding(get: { expanded ?? (d["autoExpand"] as? Bool ?? false) }, set: { expanded = $0 })
  }
}
struct Response: View {
  let text: String
  var body: some View {
    let parts = blocks(text)
    VStack(alignment: .leading, spacing: 8) {
      ForEach(parts.indices, id: \.self) { i in
        switch parts[i] {
        case .heading(let value, _): Text(inline(value)).font(.headline)
        case .quote(let value): Text(inline(value)).foregroundStyle(.secondary)
        case .text(let value): Text(inline(value))
        case .tool(let value): Text(value).font(.caption.monospaced())
        case .table(let rows):
          ScrollView(.horizontal) {
            Grid(alignment: .leading) {
              ForEach(rows.indices, id: \.self) { r in
                GridRow {
                  ForEach(rows[r].indices, id: \.self) { j in
                    Text(inline(rows[r][j])).font(.footnote).bold(r == 0)
                  }
                }
              }
            }
          }
        case .code(let code, let lang):
          VStack(alignment: .leading) {
            HStack {
              Text(lang)
              Spacer()
              Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
            }
            ScrollView(.horizontal) { Text(code).font(.footnote.monospaced()) }
          }.font(.caption).padding(12).background(panel, in: .rect(cornerRadius: 12))
        }
      }
    }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension Dictionary where Key == String, Value == Any {
  var source: String { str("source") }
  var isGalleryMedia: Bool {
    let ext = (str("name") as NSString).pathExtension.lowercased()
    return ext.isEmpty || ["png", "jpg", "jpeg", "webp", "heic", "gif", "avif", "mp4", "mov", "m4v"].contains(ext)
  }
}

struct InlineFile: View {
  @EnvironmentObject var c: Client
  let file: Obj
  @State private var thumbnail: UIImage?
  var body: some View {
    let url = c.downloaded[file.source]
    let name = file.str("name")
    Button {
      c.open(file)
    } label: {
      if let thumbnail {
        Image(uiImage: thumbnail).resizable().scaledToFit().frame(maxHeight: 310)
          .clipShape(.rect(cornerRadius: 14))
      } else {
        Label(name, systemImage: "doc.viewfinder").lineLimit(1)
      }
    }
    .accessibilityLabel(name)
    .accessibilityIdentifier(thumbnail == nil ? "attachment" : "thumbnail")
    .onAppear {
      if file.isGalleryMedia || URL(fileURLWithPath: name).isSound { c.load(file, automatic: true) }
    }
    .task(id: url) {
      guard let url else {
        thumbnail = nil
        return
      }
      let result = await Task.detached(priority: .utility) { () -> UIImage? in
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: 960,
            ] as CFDictionary)
        {
          return UIImage(cgImage: image)
        }
        if ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
          let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
          generator.maximumSize = CGSize(width: 960, height: 960)
          generator.appliesPreferredTrackTransform = true
          if let (image, _) = try? await generator.image(at: .zero) {
            return UIImage(cgImage: image)
          }
        }
        return nil
      }.value
      if !Task.isCancelled { thumbnail = result }
    }
  }
}
