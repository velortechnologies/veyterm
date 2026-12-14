import AppKit
import Security
import LocalAuthentication
import CryptoKit
import SwiftUI
import AVKit
import UniformTypeIdentifiers

typealias Object = [String: Any]
struct ChatMessage: Identifiable, Equatable { let id: String; let role: String; let text: String; let timestamp: Double?; var mediaSources:[String] = []; var autoExpand = false; var streaming = false }
struct ConversationPresentation: Equatable { var messages:[ChatMessage] = []; var live = ""; var liveRunId:String? }
struct SessionRow: Identifiable, Equatable { let id: String; let name: String; let model: String }
struct Attachment: Identifiable {
    let id: Int; let name: String; let source: String
}
enum MarkdownBlock {
    case text(String), heading(String, Int), code(String, String), table([[String]]), tool(String), quote(String)
}
func tableCells(_ line: String) -> [String] {
    var s = line.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("|") { s.removeFirst() }; if s.hasSuffix("|") { s.removeLast() }
    // Honor escaped pipes instead of creating extra columns.
    return s.replacingOccurrences(of: "\\|", with: "\u{1F}").components(separatedBy: "|")
        .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{1F}", with: "|") }
}
func blocks(_ text: String) -> [MarkdownBlock] {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    var result: [MarkdownBlock] = []; var i = 0
    // One selection range across prose, including blank lines between paragraphs.
    var prose: Range<Int>?
    func flushProse() {
        guard let range = prose else { return }
        result.append(.text(lines[range].joined(separator: "\n")))
        prose = nil
    }
    while i < lines.count {
        let line = lines[i]
        if line.trimmingCharacters(in: .whitespaces).isEmpty { i += 1; continue }
        if line.hasPrefix("```") {
            let language = String(line.dropFirst(3)); i += 1; var code: [String] = []
            while i < lines.count && !lines[i].hasPrefix("```") { code.append(lines[i]); i += 1 }
            if i < lines.count { i += 1 }
            flushProse(); result.append(.code(code.joined(separator: "\n"), language)); continue
        }
        if i + 1 < lines.count && line.contains("|") {
            let divider = tableCells(lines[i+1])
            if !divider.isEmpty && divider.allSatisfy({ cell in
                let s = cell.replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces)
                return s.count >= 3 && s.allSatisfy { $0 == "-" }
            }) {
                var rows = [tableCells(line)]; i += 2
                while i < lines.count && lines[i].contains("|") && !lines[i].isEmpty { rows.append(tableCells(lines[i])); i += 1 }
                flushProse(); result.append(.table(rows)); continue
            }
        }
        if line.hasPrefix("#") {
            let n = line.prefix(while: { $0 == "#" }).count
            if n <= 6 && line.dropFirst(n).hasPrefix(" ") {
                flushProse(); result.append(.heading(String(line.dropFirst(n+1)), n)); i += 1; continue
            }
        }
        if line.hasPrefix("⚙ ") {
            var tool = [line]; i += 1
            while i < lines.count && !lines[i].isEmpty { tool.append(lines[i]); i += 1 }
            flushProse(); result.append(.tool(tool.joined(separator: "\n"))); continue
        }
        if line.hasPrefix("> ") { flushProse(); result.append(.quote(String(line.dropFirst(2)))); i += 1; continue }
        prose = (prose?.lowerBound ?? i)..<(i + 1)
        i += 1
    }
    flushProse()
    return result
}
func inline(_ text: String) -> AttributedString {
    var value = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    // Prevent arbitrary schemes from Markdown; plain HTTP URLs are clickable too.
    for run in value.runs {
        if let link = run.link, !["https","http","mailto"].contains(link.scheme?.lowercased() ?? "") { value[run.range].link = nil }
    }
    let plain = String(value.characters)
    if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let range = Range(match.range,in: plain), let lower = AttributedString.Index(range.lowerBound,within: value),
                  let upper = AttributedString.Index(range.upperBound,within: value), let url = match.url,
                  ["https","http","mailto"].contains(url.scheme?.lowercased() ?? "") else { continue }
            value[lower..<upper].link = url
        }
    }
    return value
}
func copyText(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text,forType:.string) }

// Draft changes notify only the editor, not the conversation tree.
final class ComposerState: ObservableObject {
    @Published var text = ""
}

// Only persist recognized connection options, never the process environment.
struct GatewayProfile {
    var host = "", pin = ""
    var options:[String] = []
    static let key = "lastGatewayArguments"

    init() {}
    init?(_ args:[String]) {
        var rest = args[...]
        while let arg = rest.popFirst() {
            if arg == "--verbose" {options.append(arg);continue}
            if !arg.hasPrefix("-") {
                guard host.isEmpty else {return nil}
                host = arg
                continue
            }
            let parts = arg.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            guard var flag = parts.first.map(String.init) else {return nil}
            let value:String
            if arg.hasPrefix("-s") || arg.hasPrefix("-l") {
                flag = String(arg.prefix(2))
                var suffix = String(arg.dropFirst(2))
                if suffix.hasPrefix("=") {suffix.removeFirst()}
                guard let v = arg.count == 2 ? rest.popFirst() : suffix else {return nil}
                value = v
            } else if parts.count == 2 {value = String(parts[1])}
            else if let v = rest.popFirst() {value = v}
            else {return nil}
            switch flag {
            case "--tls-sha256": pin = value
            case "-s","--session": options += ["--session",value]
            case "--agent-avatar","--user-avatar","-l","--log":
                let path = URL(fileURLWithPath:(value as NSString).expandingTildeInPath).standardizedFileURL.path
                options += [flag == "-l" ? "--log" : flag,path]
            default: return nil // Never silently restore --tls-insecure.
            }
        }
        guard !host.isEmpty else {return nil}
    }

    var arguments:[String] { [host] + (pin.isEmpty ? [] : ["--tls-sha256",pin]) + options }

    static func last(_ defaults:UserDefaults = .standard)->GatewayProfile {
        if let args = defaults.stringArray(forKey:key), let profile = GatewayProfile(args) {return profile}
        var profile = GatewayProfile()
        profile.host = defaults.string(forKey:"gateway") ?? ""
        profile.pin = defaults.string(forKey:"tlsPin") ?? ""
        return profile
    }

    // Ad-hoc builds lack the entitlement for the data protection Keychain.
    // The device-bound private key is usable only with user presence.
    private struct Envelope:Codable {
        let wrappedKey:Data
        let ephemeralPublic:Data
        let ciphertext:Data
    }
    private var binding:Data {
        Data(("veyterm.gateway.v1:" + String(host.utf8.count) + ":" + host + pin).utf8)
    }
    private func tokenURL() throws -> URL {
        let directory = try FileManager.default.url(for:.applicationSupportDirectory,
            in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("Veyterm/Credentials",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,
            attributes:[.posixPermissions:0o700])
        let name = SHA256.hash(data:binding).map {String(format:"%02x",$0)}.joined()
        return directory.appendingPathComponent(name + ".sealed")
    }
    private func derive(_ secret:SharedSecret)->SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using:SHA256.self,salt:binding,
            sharedInfo:Data("Veyterm token v1".utf8),outputByteCount:32)
    }
    func savedToken() async throws -> String? {
        let url = try tokenURL()
        guard FileManager.default.fileExists(atPath:url.path) else {return nil}
        let info = binding
        return try await Task.detached {
            let envelope = try JSONDecoder().decode(Envelope.self,from:Data(contentsOf:url))
            let context = LAContext()
            context.localizedReason = "Connect to the saved Veyterm Gateway"
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation:envelope.wrappedKey,authenticationContext:context)
            let peer = try P256.KeyAgreement.PublicKey(rawRepresentation:envelope.ephemeralPublic)
            let box = try AES.GCM.SealedBox(combined:envelope.ciphertext)
            // This is the only operation that requests authentication.
            let shared = try key.sharedSecretFromKeyAgreement(with:peer)
            let data = try AES.GCM.open(box,using:derive(shared),authenticating:info)
            return String(data:data,encoding:.utf8)
        }.value
    }
    func saveToken(_ token:String) throws {
        guard let acl = SecAccessControlCreateWithFlags(nil,kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.privateKeyUsage,.userPresence],nil) else {throw CocoaError(.featureUnsupported)}
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl:acl)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with:key.publicKey)
        let box = try AES.GCM.seal(Data(token.utf8),using:derive(shared),authenticating:binding)
        guard let ciphertext = box.combined else {throw CocoaError(.fileWriteUnknown)}
        let envelope = Envelope(wrappedKey:key.dataRepresentation,
            ephemeralPublic:ephemeral.publicKey.rawRepresentation,ciphertext:ciphertext)
        try JSONEncoder().encode(envelope).write(to:tokenURL(),options:.atomic)
    }

    func automaticToken(manual:Bool) async throws -> String? {
        guard !manual, !host.isEmpty, !host.hasPrefix("-"),
              let token = try await savedToken(), !token.isEmpty else {return nil}
        return token
    }

    @MainActor static func prompt(token:inout String, restored:inout Bool) async throws -> GatewayProfile? {
        let previous = last()
        let alert = NSAlert()
        alert.messageText = "Connect to Gateway"
        alert.informativeText = "Leave Token empty to unlock the saved token."
        alert.addButton(withTitle:"Connect");alert.addButton(withTitle:"Cancel")
        let form = NSView(frame:NSRect(x:0,y:0,width:440,height:104))
        let host = NSTextField(string:previous.host)
        let secret = NSSecureTextField(frame:.zero)
        if !previous.host.isEmpty, let url = try? previous.tokenURL(),
           FileManager.default.fileExists(atPath:url.path) {
            secret.placeholderString = "••••••••"
            alert.informativeText = "Connect to unlock the saved token, or enter a new one."
        } else {secret.placeholderString = "Saved or new token"}
        let pin = NSTextField(string:previous.pin)
        pin.placeholderString = "Optional SHA-256 fingerprint"
        host.placeholderString = "host:port"
        for (index,field) in [host,secret,pin].enumerated() {
            let label = NSTextField(labelWithString:["Gateway","Token","TLS pin"][index])
            let y = CGFloat(74 - index * 36)
            label.frame = NSRect(x:0,y:y+4,width:72,height:20)
            field.frame = NSRect(x:76,y:y,width:364,height:26)
            field.usesSingleLineMode = true
            field.setAccessibilityLabel(label.stringValue)
            form.addSubview(label);form.addSubview(field)
        }
        pin.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        alert.accessoryView = form
        alert.window.initialFirstResponder = previous.host.isEmpty ? host : secret
        while alert.runModal() == .alertFirstButtonReturn {
            var profile = previous
            profile.host = host.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            profile.pin = pin.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !profile.host.isEmpty, !profile.host.hasPrefix("-") else {
                alert.informativeText = "Enter a Gateway address.";continue
            }
            if profile.host != previous.host || profile.pin != previous.pin {profile.options = []}
            restored = secret.stringValue.isEmpty
            token = restored ? (try await profile.savedToken() ?? "") : secret.stringValue
            if !token.isEmpty {return profile}
            secret.placeholderString = "Enter token"
            alert.informativeText = "No saved token for this Gateway and fingerprint. Enter a token."
            alert.window.initialFirstResponder = secret
        }
        return nil
    }
}

final class Client: ObservableObject {
    @Published var composerFocusRequest = 0
    @Published var returnToChatRequest = 0
    func returnToChat() {
        showingEmoji = false;choiceKind = nil
        attachmentPanel?.cancel(nil)
        if selected != nil {showingPicker = false}
        returnToChatRequest += 1;composerFocusRequest += 1
    }
    @Published var showingPicker = true
    @Published var verbose = false
    @Published var showingEmoji = false
    @Published var emojiCategory = 0
    @Published var emojiSelection = 0
    @Published var scrollToLatestRequest = 0
    weak var composerView:InputTextView?
    var attachmentPanel:NSOpenPanel?
    func toggleVerbose() {send(["action":"toggleVerbose"])}
    func insertEmoji(_ emoji:String,closePicker:Bool = true) {
        if let view = composerView {view.insertText(emoji,replacementRange:NSRange(location:NSNotFound,length:0));composer = view.string}
        else {composer += emoji}
        if closePicker {showingEmoji = false;composerFocusRequest += 1}
    }
    @Published var agentAvatar: NSImage?
    @Published var userAvatar: NSImage?
    private var presentationSession:String?
    @Published var presentation = ConversationPresentation()
    var messages:[ChatMessage] {
        get {presentation.messages}
        set {presentation.messages = newValue}
    }
    @Published var sessions: [SessionRow] = []
    @Published var selected: String?
    @Published var connection = "DISCONNECTED"
    @Published var notice = "Connecting…"
    @Published var text = ""
    var live:String {presentation.live}
    var liveRunId:String? {presentation.liveRunId}
    var displayMessages:[ChatMessage] {
        var result = messages.filter {!$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !$0.mediaSources.isEmpty}
        if !live.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let id = liveRunId.map {"run-" + $0} ?? "live"
            // A single identity survives the handoff from streaming to final.
            if !result.contains(where:{$0.id == id}) {
                result.append(ChatMessage(id:id,role:"assistant",text:live,timestamp:nil,streaming:true))
            }
        }
        return result
    }
    let composerState = ComposerState()
    var composer:String {
        get {composerState.text}
        set {if composerState.text != newValue {composerState.text = newValue}}
    }
    @Published var working = false
    @Published var model = "default"
    @Published var thinking = "default"
    @Published var reasoning = "off"
    @Published var models: [String] = []
    @Published var modelOptions:[String] = []
    @Published var thinkingOptions:[String] = []
    @Published var choiceKind:String?
    var autoPreviewAttempted:Set<String> = []
    func openChoice(_ kind:String) {choiceKind = kind;send(["action":"models"])}
    @Published var context = ""
    @Published var quota = ""
    @Published var attachments: [Attachment] = []
    @Published var downloaded: [Int: URL] = [:]
    @Published var loading: Set<Int> = []
    var process: Process?
    var input: FileHandle?
    var pending = Data()
    var panels: [NSWindow] = []
    var temporaryPastes: [URL] = []
    var closing = false
    var window: NSWindow?
    var onConnected:(()->Void)?
    func start(arguments: [String], environment: [String:String]) {
        let p = Process()
        p.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/veyterm-gui-bridge")
        p.arguments = arguments; p.environment = environment
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = stderr; input = stdin.fileHandleForWriting
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        // Drain diagnostics, never expose secrets to a rendered document.
        stderr.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        p.terminationHandler = { [weak self] process in DispatchQueue.main.async {
            guard let self = self, !self.closing else { return }
            self.connection = "CLIENT STOPPED"; self.working = false
            self.notice = "Client exited (\(process.terminationStatus)). Check connection arguments and token, then relaunch."
        }}
        do { try p.run(); process = p } catch { notice = error.localizedDescription }
    }
    func consume(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of:10) {
            let line = pending.prefix(upTo:newline); pending.removeSubrange(...newline)
            guard let value = (try? JSONSerialization.jsonObject(with:line)) as? Object else { continue }
            apply(value)
        }
    }
    func apply(_ v: Object) {
        let type = v["type"] as? String
        if type == "media" || type == "mediaError" {
            guard v["session"] as? String == selected, let id = v["id"] as? Int else { return }
            loading.remove(id)
            if type == "mediaError" { notice = v["error"] as? String ?? "Download failed"; return }
            guard let path = v["path"] as? String, let item = attachments.first(where: {$0.id == id}),
                  item.source == v["source"] as? String else { return }
            downloaded[id] = URL(fileURLWithPath:path); return
        }
        guard type == "state" else { return }
        let next = v["selected"] as? String
        if next != selected { downloaded.removeAll(); loading.removeAll(); autoPreviewAttempted.removeAll(); if next != nil {showingPicker = false} }
        if next != selected, next != nil {composerFocusRequest += 1}
        selected = next
        sessions = (v["sessions"] as? [Object] ?? []).compactMap { v in
            guard let key = v["key"] as? String else { return nil }
            return SessionRow(id:key,name:v["name"] as? String ?? key,model:v["model"] as? String ?? "")
        }
        verbose = v["verbose"] as? Bool ?? false
        let title = selected.flatMap {key in sessions.first(where:{$0.id == key})?.name} ?? "Conversations"
        let authority = v["authority"] as? String ?? ""
        window?.title = ["Veyterm", authority, title].filter {!$0.isEmpty}.joined(separator:" · ")
        connection = v["connection"] as? String ?? ""; notice = v["notice"] as? String ?? ""
        if connection.hasPrefix("CONNECTED "), let callback = onConnected {
            onConnected = nil
            callback()
        }
        working = v["working"] as? Bool ?? false
        let records = v["messages"] as? [Object] ?? []
        // History lacks live run IDs. Match each prior bubble at most once,
        // preserving distinct repeated messages and disclosure/layout state.
        var reusable = next == presentationSession ? displayMessages : []
        let newMessages = records.enumerated().compactMap { index,record -> ChatMessage? in
            let d = record["data"] as? Object ?? [:]
            let tool = record["type"] as? String == "tool_call"
            let role = tool ? "tool" : (d["role"] as? String ?? "")
            guard ["user","assistant","tool"].contains(role) else {return nil}
            var body = d["text"] as? String ?? ""
            if tool {
                body = d["name"] as? String ?? "Tool"
                if let args = d["args"], JSONSerialization.isValidJSONObject(args),
                   let data = try? JSONSerialization.data(withJSONObject:args,options:[.prettyPrinted,.sortedKeys]), let text = String(data:data,encoding:.utf8) {body += "\n" + text}
                body = d["displayText"] as? String ?? body
            }
            let media = d["media"] as? [String] ?? []
            let explicitID = (d["runId"] as? String).map {"run-" + $0}
            let match = reusable.firstIndex {old in
                if let explicitID, old.id == explicitID {return true}
                return old.role == role && old.text == body && old.mediaSources == media
            }
            let priorID = match.map {reusable.remove(at:$0).id}
            return ChatMessage(id:explicitID ?? priorID ?? UUID().uuidString,role:role,text:body,timestamp:record["timestamp"] as? Double,mediaSources:media,autoExpand:d["autoExpand"] as? Bool ?? false)
        }
        var nextLive = v["live"] as? String ?? ""
        let nextRun = v["liveRunId"] as? String
        // A wire projection may clear its buffer before the final arrives.
        // Keep the last rendered text during that same-run gap. The raw bridge
        // buffer still resets, so subsequent deltaText is accumulated correctly.
        if next == presentationSession, let nextRun, nextRun == presentation.liveRunId,
           nextLive.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
           !newMessages.contains(where:{$0.id == "run-" + nextRun}) {
            nextLive = presentation.live
        }
        let nextPresentation = ConversationPresentation(messages:newMessages,live:nextLive,liveRunId:nextRun)
        presentationSession = next
        if presentation != nextPresentation {presentation = nextPresentation}
        let nextText = v["text"] as? String ?? ""; if text != nextText { text = nextText }
        model = v["model"] as? String ?? "default"; thinking = v["thinking"] as? String ?? "default"; reasoning = v["reasoning"] as? String ?? "off"
        context = v["context"] as? String ?? ""; quota = v["quota"] as? String ?? ""
        modelOptions = v["modelOptions"] as? [String] ?? ["default"]
        thinkingOptions = v["thinkingOptions"] as? [String] ?? ["default"]
        models = (v["models"] as? [Object] ?? []).compactMap { m in
            guard let p = m["provider"] as? String, let id = m["id"] as? String else { return nil }; return p + "/" + id
        }
        attachments = (v["media"] as? [Object] ?? []).compactMap { a in
            guard let id = a["id"] as? Int else {return nil}
            return Attachment(id:id,name:a["name"] as? String ?? "Attachment",source:a["source"] as? String ?? "")
        }
        for source in v["newMedia"] as? [String] ?? [] {
            guard let item = attachments.first(where:{$0.source == source}),
                  autoPreviewAttempted.insert(source).inserted,
                  downloaded[item.id] == nil, !loading.contains(item.id) else {continue}
            let ext = URL(fileURLWithPath:item.name).pathExtension
            let sourceExt = URL(string:source)?.pathExtension ?? ""
            if let type = UTType(filenameExtension:ext.isEmpty ? sourceExt : ext), type.conforms(to:.image) || type.conforms(to:.movie) {
                preview(item.id)
            }
        }
        if let path = ProcessInfo.processInfo.environment["VEYTERM_GUI_STATUS_FILE"] {
            let status: Object = ["connected":connection.hasPrefix("CONNECTED"),"sessions":sessions.count,"selected":selected != nil,"working":working]
            if let data = try? JSONSerialization.data(withJSONObject:status) {try? data.write(to:URL(fileURLWithPath:path),options:.atomic)}
        }
        if let restored = v["input"] as? String, !restored.isEmpty { composer = restored; send(["action":"clearInput"]) }
    }
    func send(_ object: Object) {
        guard let data = try? JSONSerialization.data(withJSONObject:object) else { return }
        do { try input?.write(contentsOf:data + Data([10])) } catch { notice = error.localizedDescription }
    }
    func select(_ key: String) { composerFocusRequest += 1; showingPicker = false; send(["action":"select","text":key]); send(["action":"models"]) }
    func submit(attachmentChooser:(()->Void)? = nil) {
        guard selected != nil, !composer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return}
        if composer.trimmingCharacters(in:.whitespacesAndNewlines) == "/attach" {
            if let attachmentChooser {attachmentChooser()} else {chooseAttachment()};return
        }
        scrollToLatestRequest += 1
        let message = composer; composer = ""; send(["action":"send","text":message])
    }
    func command(_ value: String) { send(["action":"send","text":value]) }
    func attach(_ path: String) {
        let escaped = path.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:" ",with:"\\ ")
        var caption = composer
        if caption.trimmingCharacters(in:.whitespacesAndNewlines) == "/attach" {caption = ""}
        else if caption.hasPrefix("/attach ") {
            var escapedChar = false;var split: String.Index?
            for index in caption.indices.dropFirst(8) {
                let char = caption[index]
                if escapedChar {escapedChar = false;continue}
                if char == "\\" {escapedChar = true;continue}
                if char == " " {split = caption.index(after:index);break}
            }
            caption = split.map {String(caption[$0...])} ?? ""
        }
        composer = "/attach " + escaped + " " + caption
        composerFocusRequest += 1
    }
    func pasteAttachment() -> Bool {
        if let urls = NSPasteboard.general.readObjects(forClasses:[NSURL.self], options:[.urlReadingFileURLsOnly:true]) as? [URL], let url = urls.first { attach(url.path); return true }
        if let data = NSPasteboard.general.data(forType:.png) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("veyterm-paste-\(UUID().uuidString).png")
            do { try data.write(to:url, options:.atomic); temporaryPastes.append(url); attach(url.path); return true } catch {notice = error.localizedDescription}
        }
        return false
    }
    func chooseAttachment() {
        guard attachmentPanel == nil else {return}
        let p = NSOpenPanel();p.canChooseDirectories = false;p.allowsMultipleSelection = false;attachmentPanel = p
        let complete:(NSApplication.ModalResponse)->Void = { [weak self] response in
            guard let self else {return};self.attachmentPanel = nil
            if response == .OK, let url = p.url {self.attach(url.path)}
        }
        if let window {p.beginSheetModal(for:window,completionHandler:complete)} else {complete(p.runModal())}
    }
    func saveTranscript() {
        let p = NSSavePanel(); p.nameFieldStringValue = "conversation.ndjson"
        if p.runModal() == .OK, let url = p.url { command("/save " + url.path) }
    }
    func preview(_ id: Int) { loading.insert(id); send(["action":"preview","id":id]) }
    func saveMedia(_ item: Attachment) {
        guard let url = downloaded[item.id] else { return }
        let p = NSSavePanel(); p.nameFieldStringValue = URL(fileURLWithPath:item.name).pathExtension.isEmpty ? url.lastPathComponent : item.name
        if p.runModal() == .OK, let dest = p.url {
            do { try Data(contentsOf:url).write(to:dest, options:.atomic) } catch {notice = error.localizedDescription}
        }
    }
    func openMedia(_ item: Attachment) {
        guard let url = downloaded[item.id] else { return }
        let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:900,height:650),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
        panel.title = item.name; panel.isReleasedWhenClosed = false
        if let image = NSImage(contentsOf:url) {
            let view = NSImageView(); view.image = image; view.imageScaling = .scaleProportionallyUpOrDown; panel.contentView = view
        } else if isAV(url,item.name) {
            let view = SaveablePlayerView(); view.player = AVPlayer(url:url); view.controlsStyle = .floating; view.saveAction = { [weak self] in self?.saveMedia(item) }; panel.contentView = view
        } else { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
        panels.append(panel); panel.center(); panel.makeKeyAndOrderFront(nil)
    }
    func close() {
        guard !closing else {return}
        closing = true; send(["action":"quit"]); try? input?.close()
        process?.terminationHandler = nil
        for url in temporaryPastes { try? FileManager.default.removeItem(at:url) }
        for p in panels { if let v = p.contentView as? AVPlayerView { v.player?.pause() };p.close() }
        panels.removeAll();window = nil
    }
}
func isAV(_ url:URL,_ name:String)->Bool {
    let ext = URL(fileURLWithPath:name).pathExtension.isEmpty ? url.pathExtension : URL(fileURLWithPath:name).pathExtension
    guard let type = UTType(filenameExtension:ext) else {return false}
    return type.conforms(to:.movie) || type.conforms(to:.audio)
}
final class SaveablePlayerView: AVPlayerView {
    var saveAction:(()->Void)?
    override func rightMouseDown(with event:NSEvent) {
        let menu = NSMenu()
        let item = NSMenuItem(title:"Save as…",action:#selector(saveVideo),keyEquivalent:"")
        item.target = self;menu.addItem(item);NSMenu.popUpContextMenu(menu,with:event,for:self)
    }
    @objc func saveVideo() {saveAction?()}
}
struct NativePlayer: NSViewRepresentable {
    let url: URL
    var onSave:()->Void
    func makeNSView(context:Context)->SaveablePlayerView { let view = SaveablePlayerView(); view.saveAction = onSave; view.controlsStyle = .inline; view.player = AVPlayer(url:url); return view }
    func updateNSView(_ view:SaveablePlayerView, context:Context) {
        view.saveAction = onSave
        if (view.player?.currentItem?.asset as? AVURLAsset)?.url != url {view.player?.pause();view.player = AVPlayer(url:url)}
    }
    static func dismantleNSView(_ view:SaveablePlayerView,coordinator:()) {view.player?.pause();view.player = nil}
}
final class InputTextView: NSTextView {
    var focusRequest = -1
    var wantsFocus = false
    func focusWhenReady() {
        guard wantsFocus, let window = window else {return}
        wantsFocus = false
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else {return}
            window.makeFirstResponder(self)
        }
    }
    override func viewDidMoveToWindow() {super.viewDidMoveToWindow();focusWhenReady()}
    var submit: (() -> Void)?
    var complete: (() -> Void)?
    var attachmentPaste: (() -> Bool)?
    override func keyDown(with event:NSEvent) {
        if event.keyCode == 36 && !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.option) {
            if hasMarkedText() {super.keyDown(with:event)} else {submit?()}; return
        }
        if event.keyCode == 48 {complete?();return}
        super.keyDown(with:event)
    }
    override func paste(_ sender:Any?) {
        if attachmentPaste?() == true {return}; super.paste(sender)
    }
}
struct Composer: NSViewRepresentable {
    @ObservedObject var client: Client
    @ObservedObject var draft: ComposerState
    init(client:Client) {
        self.client = client
        self.draft = client.composerState
    }
    class Coordinator: NSObject,NSTextViewDelegate {
        var client: Client
        init(_ client:Client) {self.client = client}
        func textDidChange(_ notification:Notification) {if let v = notification.object as? NSTextView {client.composer = v.string}}
    }
    func makeCoordinator()->Coordinator {Coordinator(client)}
    func makeNSView(context:Context)->NSScrollView {
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = InputTextView(); text.isRichText = false; text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false; text.font = .systemFont(ofSize:14)
        text.textContainerInset = NSSize(width:8,height:8); text.autoresizingMask = [.width]
        text.isHorizontallyResizable = false; text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true; text.delegate = context.coordinator
        text.submit = {client.submit()}; text.complete = {client.send(["action":"complete","text":client.composer])}
        text.attachmentPaste = {client.pasteAttachment()}
        client.composerView = text
        scroll.documentView = text; return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let text = scroll.documentView as? InputTextView else {return}
        if text.focusRequest != client.composerFocusRequest {
            text.focusRequest = client.composerFocusRequest; text.wantsFocus = true; text.focusWhenReady()
        }
        if text.string != client.composer {text.string = client.composer;text.setSelectedRange(NSRange(location:(text.string as NSString).length,length:0))}
    }
}
struct ToolDisclosure:View {
    let text:String
    let verbose:Bool
    @State var expanded:Bool
    init(text:String,verbose:Bool = false) {
        self.text = text;self.verbose = verbose
        _expanded = State(initialValue:verbose)
    }
    var body:some View {
        DisclosureGroup(text.components(separatedBy:"\n").first ?? "Tool",isExpanded:$expanded) {
            Text(text).font(.system(size:12,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

final class LinkTextView:NSTextView {
    var linkCursorRects:[NSRect] = []
    override var acceptsFirstResponder:Bool {true}
    override func resetCursorRects() {
        super.resetCursorRects()
        linkCursorRects.removeAll()
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage else {return}
        layout.ensureLayout(for:container)
        storage.enumerateAttribute(.link,in:NSRange(location:0,length:storage.length)) {value,range,_ in
            guard value != nil else {return}
            let glyphs = layout.glyphRange(forCharacterRange:range,actualCharacterRange:nil)
            layout.enumerateEnclosingRects(forGlyphRange:glyphs,withinSelectedGlyphRange:NSRange(location:NSNotFound,length:0),in:container) {rect,_ in
                let area = rect.offsetBy(dx:self.textContainerOrigin.x,dy:self.textContainerOrigin.y).intersection(self.visibleRect)
                if !area.isEmpty {self.linkCursorRects.append(area);self.addCursorRect(area,cursor:.pointingHand)}
            }
        }
    }
}
struct LinkedText:NSViewRepresentable {
    let value:AttributedString
    var font:NSFont = .systemFont(ofSize:NSFont.systemFontSize)
    var color:NSColor = .labelColor
    func makeNSView(context:Context)->LinkTextView {
        let view = LinkTextView()
        view.isEditable = false;view.isSelectable = true;view.drawsBackground = false
        view.textContainerInset = .zero;view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false;view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.linkTextAttributes = [.foregroundColor:NSColor.linkColor,.cursor:NSCursor.pointingHand]
        view.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        return view
    }
    func updateNSView(_ view:LinkTextView,context:Context) {
        let result = NSMutableAttributedString(string:"")
        for run in value.runs {
            var f = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {f = .monospacedSystemFont(ofSize:font.pointSize,weight:.regular)}
            if intent.contains(.stronglyEmphasized) {f = NSFontManager.shared.convert(f,toHaveTrait:.boldFontMask)}
            if intent.contains(.emphasized) {f = NSFontManager.shared.convert(f,toHaveTrait:.italicFontMask)}
            var attrs:[NSAttributedString.Key:Any] = [.font:f,.foregroundColor:color]
            if intent.contains(.strikethrough) {attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue}
            if let url = run.link {attrs[.link] = url;attrs[.cursor] = NSCursor.pointingHand;attrs[.foregroundColor] = NSColor.linkColor}
            result.append(NSAttributedString(string:String(value[run.range].characters),attributes:attrs))
        }
        if view.textStorage?.isEqual(to:result) != true {view.textStorage?.setAttributedString(result)}
        view.window?.invalidateCursorRects(for:view)
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:LinkTextView,context:Context)->CGSize? {
        let width = max(1,proposal.width ?? 300)
        nsView.textContainer?.containerSize = NSSize(width:width,height:CGFloat.greatestFiniteMagnitude)
        guard let layout = nsView.layoutManager, let container = nsView.textContainer else {return nil}
        layout.ensureLayout(for:container)
        return CGSize(width:width,height:ceil(layout.usedRect(for:container).height))
    }
}
struct InlineText:View {
    let text:String
    var font:NSFont = .systemFont(ofSize:NSFont.systemFontSize)
    var color:NSColor = .labelColor
    var body:some View {
        let value = inline(text)
        if value.runs.contains(where:{$0.link != nil}) {
            LinkedText(value:value,font:font,color:color)
        } else {
            Text(value).font(Font(font)).foregroundStyle(Color(nsColor:color)).textSelection(.enabled)
        }
    }
}
struct MarkdownView: View {
    let text: String
    var verbose = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            ForEach(Array(blocks(text).enumerated()),id:\.offset) { _,block in
                switch block {
                case .heading(let s,let level):
                    InlineText(text:s,font:level == 1 ? .systemFont(ofSize:22) : .boldSystemFont(ofSize:13)).padding(.top,8).textSelection(.enabled)
                case .text(let s):
                    InlineText(text:s).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                case .quote(let s):
                    HStack {Rectangle().fill(Color.accentColor).frame(width:3);InlineText(text:s,color:.secondaryLabelColor).textSelection(.enabled)}.padding(.leading,8)
                case .code(let code,let language):
                    VStack(alignment:.leading,spacing:8) {
                        HStack {Text(language.isEmpty ? "Code" : language).font(.caption).foregroundStyle(.secondary);Spacer();Button {copyText(code)} label:{Image(systemName:"doc.on.doc")}.buttonStyle(.borderless).help("Copy code")}
                        // Size the viewport to the entire fence, not just its first line.
                        ScrollView(.horizontal) {
                            Text(verbatim:code)
                                .font(.system(size:12,design:.monospaced))
                                .lineLimit(nil)
                                .textSelection(.enabled)
                                .fixedSize(horizontal:true,vertical:true)
                        }
                        .fixedSize(horizontal:false,vertical:true)
                    }.padding(12).background(Color(nsColor:.textBackgroundColor)).cornerRadius(8)
                case .table(let rows): MarkdownTable(rows:rows)
                case .tool(let s):
                    ToolDisclosure(text:s,verbose:verbose).padding(10).background(Color.secondary.opacity(0.08)).cornerRadius(8)
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
struct MarkdownTable: View {
    let rows:[[String]]
    var widths:[CGFloat] {
        let count = rows.map(\.count).max() ?? 0
        return (0..<count).map { column in CGFloat(min(320,max(100,(rows.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0)*7+24))) }
    }
    var body: some View {
        ScrollView(.horizontal) {
            VStack(spacing:0) {
                ForEach(Array(rows.enumerated()),id:\.offset) { index,row in
                    HStack(spacing:0) {
                        ForEach(Array(widths.enumerated()),id:\.offset) { column,width in
                            InlineText(text:column < row.count ? row[column] : "",font:.systemFont(ofSize:13,weight:index == 0 ? .semibold : .regular))
                                .textSelection(.enabled).frame(width:width,alignment:.leading).padding(8)
                                .frame(maxHeight:.infinity,alignment:.topLeading).border(Color.secondary.opacity(0.2),width:0.5)
                        }
                    }.fixedSize(horizontal:false,vertical:true).background(index == 0 ? Color.accentColor.opacity(0.12) : Color.clear)
                }
            }
        }.padding(.vertical,8)
    }
}
struct AttachmentView: View {
    @ObservedObject var client:Client
    let item:Attachment
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Image(systemName:"paperclip");Text(item.name).lineLimit(1);Spacer()
                if client.downloaded[item.id] != nil {
                    Button("Open") {client.openMedia(item)}
                    Button("Save as…") {client.saveMedia(item)}
                } else {
                    Button(client.loading.contains(item.id) ? "Loading…" : "Load preview") {client.preview(item.id)}.disabled(client.loading.contains(item.id))
                }
            }
            if let url = client.downloaded[item.id] {
                if let image = NSImage(contentsOf:url) {
                    Image(nsImage:image).resizable().scaledToFit().frame(maxHeight:440).onTapGesture {client.openMedia(item)}
                } else if isAV(url,item.name) {NativePlayer(url:url,onSave:{client.saveMedia(item)}).frame(height:320)}
            }
        }.padding(12).background(Color.secondary.opacity(0.07)).cornerRadius(10)
        .contextMenu {
            if client.downloaded[item.id] != nil {
                Button("Save as…") {client.saveMedia(item)}
                Button("Open preview") {client.openMedia(item)}
                if let url = client.downloaded[item.id], let image = NSImage(contentsOf:url) {
                    Button("Copy image") {NSPasteboard.general.clearContents();NSPasteboard.general.writeObjects([image])}
                }
            } else { Button("Load preview") {client.preview(item.id)} }
        }
    }
}
// Disable follow synchronously on upward intent, before AppKit scroll handling.
// It never rearms at an animation's intermediate near-bottom position.
final class FlippedTestDocument:NSView {override var isFlipped:Bool {true}}
struct ScrollObserver: NSViewRepresentable {
    var reading:()->Void
    var reachedBottom:()->Void = {}
    var bottomChanged:(Bool)->Void = {_ in}
    var keyboardBlocked:()->Bool = {false}
    var followsBottom:()->Bool = {false}
    class ObserverView:NSView {
        var reading:(()->Void)?
        var reachedBottom:(()->Void)?
        var bottomChanged:((Bool)->Void)?
        var keyboardBlocked:(()->Bool)?
        var followsBottom:(()->Bool)?
        private var pinning = false
        // Apply the final clip origin in the same layout turn, before display.
        // Queued ScrollViewReader corrections expose an intermediate frame.
        func pinBottom() {
            guard !pinning, followsBottom?() == true,
                  let scroll = enclosingScrollView, let document = scroll.documentView else {return}
            let clip = scroll.contentView
            let y = max(0,document.frame.height-clip.bounds.height)
            guard abs(clip.bounds.origin.y-y) > 0.5 else {return}
            pinning = true
            NSAnimationContext.runAnimationGroup {context in
                context.duration = 0;context.allowsImplicitAnimation = false
                clip.scroll(to:NSPoint(x:clip.bounds.origin.x,y:y))
                scroll.reflectScrolledClipView(clip)
            }
            pinning = false
        }
        override func layout() {
            super.layout()
            pinBottom()
        }
        var boundsMonitor:Any?
        var documentMonitor:Any?
        var reportedBottom = true
        func reportPosition() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else {return}
            let gap = document.bounds.height - scroll.contentView.bounds.maxY
            let bottom = gap <= 28 ? true : (gap > 64 ? false : reportedBottom)
            if bottom != reportedBottom {reportedBottom = bottom;bottomChanged?(bottom)}
            checkUserBottom()
        }
        var liveScrollMonitor:Any?
        var liveScrollStart:Any?
        var previousUserY:CGFloat = 0
        var downwardIntent = false
        func checkUserBottom() {
            guard downwardIntent, let scroll = enclosingScrollView, let document = scroll.documentView else {return}
            if document.bounds.height - scroll.contentView.bounds.maxY <= 28 {reachedBottom?();downwardIntent = false}
        }
        var monitor:Any?
        var handleInput:((NSEvent)->NSEvent?)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor = monitor {NSEvent.removeMonitor(monitor);self.monitor = nil}
            if let boundsMonitor {NotificationCenter.default.removeObserver(boundsMonitor);self.boundsMonitor = nil}
            if let documentMonitor {NotificationCenter.default.removeObserver(documentMonitor);self.documentMonitor = nil}
            if let liveScrollMonitor {NotificationCenter.default.removeObserver(liveScrollMonitor);self.liveScrollMonitor = nil}
            if let liveScrollStart {NotificationCenter.default.removeObserver(liveScrollStart);self.liveScrollStart = nil}
            guard window != nil else {return}
            if let scroll = enclosingScrollView {
                scroll.contentView.postsBoundsChangedNotifications = true
                scroll.documentView?.postsFrameChangedNotifications = true
                boundsMonitor = NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main) { [weak self] _ in self?.reportPosition() }
                if let document = scroll.documentView {
                    documentMonitor = NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:document,queue:.main) { [weak self] _ in self?.pinBottom();self?.reportPosition() }
                }
                liveScrollStart = NotificationCenter.default.addObserver(forName:NSScrollView.willStartLiveScrollNotification,object:scroll,queue:.main) { [weak self,weak scroll] _ in
                    self?.previousUserY = scroll?.contentView.bounds.origin.y ?? 0
                }
                liveScrollMonitor = NotificationCenter.default.addObserver(forName:NSScrollView.didLiveScrollNotification,object:scroll,queue:.main) { [weak self,weak scroll] _ in
                    guard let self, let scroll else {return}
                    let y = scroll.contentView.bounds.origin.y
                    if y < self.previousUserY {self.downwardIntent = false;self.reading?()}
                    else if y > self.previousUserY {self.downwardIntent = true;self.checkUserBottom()}
                    self.previousUserY = y
                }
            }
            handleInput = { [weak self] event in
                guard let self = self, event.window === self.window, let scroll = self.enclosingScrollView else {return event}
                if event.type == .keyDown && self.keyboardBlocked?() == true {return event}
                if event.type == .scrollWheel {
                    let point = scroll.convert(event.locationInWindow,from:nil)
                    if scroll.bounds.contains(point) {
                        if event.scrollingDeltaY > 0 {self.downwardIntent = false;self.reading?()}
                        else if event.scrollingDeltaY < 0 {
                            self.downwardIntent = true
                            DispatchQueue.main.async { [weak self] in self?.checkUserBottom() }
                        }
                    }
                    return event
                }
                // Preserve normal cursor movement in the composer and search fields.
                if event.window?.firstResponder is NSTextView && ![UInt16(116),UInt16(121)].contains(event.keyCode) {return event}
                if [UInt16(126),UInt16(116),UInt16(115)].contains(event.keyCode) {
                    self.downwardIntent = false;self.reading?()
                    let clip = scroll.contentView
                    let amount:CGFloat = event.keyCode == 126 ? 42 : clip.bounds.height * 0.8
                    let y = event.keyCode == 115 ? 0 : max(0,clip.bounds.origin.y-amount)
                    clip.scroll(to:NSPoint(x:clip.bounds.origin.x,y:y));scroll.reflectScrolledClipView(clip)
                    return nil
                }
                if [UInt16(125),UInt16(121),UInt16(119)].contains(event.keyCode) {
                    let clip = scroll.contentView
                    let maximum = max(0,(scroll.documentView?.bounds.height ?? 0)-clip.bounds.height)
                    let amount:CGFloat = event.keyCode == 125 ? 42 : clip.bounds.height * 0.8
                    let y = event.keyCode == 119 ? maximum : min(maximum,clip.bounds.origin.y+amount)
                    self.downwardIntent = true
                    clip.scroll(to:NSPoint(x:0,y:y));scroll.reflectScrolledClipView(clip);self.checkUserBottom()
                    return nil
                }
                return event
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.scrollWheel],handler:handleInput!)
        }
        deinit {
            if let monitor {NSEvent.removeMonitor(monitor)}
            if let boundsMonitor {NotificationCenter.default.removeObserver(boundsMonitor)}
            if let documentMonitor {NotificationCenter.default.removeObserver(documentMonitor)}
            if let liveScrollMonitor {NotificationCenter.default.removeObserver(liveScrollMonitor)}
            if let liveScrollStart {NotificationCenter.default.removeObserver(liveScrollStart)}
        }
    }
    func makeNSView(context:Context)->ObserverView {let v = ObserverView();v.reading = reading;v.reachedBottom = reachedBottom;v.bottomChanged = bottomChanged;v.keyboardBlocked = keyboardBlocked;v.followsBottom = followsBottom;return v}
    func updateNSView(_ view:ObserverView,context:Context) {view.reading = reading;view.reachedBottom = reachedBottom;view.bottomChanged = bottomChanged;view.keyboardBlocked = keyboardBlocked;view.followsBottom = followsBottom}
}
struct Avatar: View {
    let image:NSImage?
    let user:Bool
    var size:CGFloat = 34
    var body:some View {
        Group {
            if let image = image {Image(nsImage:image).resizable().scaledToFill()}
            else {ZStack {Circle().fill(user ? Color.blue.opacity(0.14) : Color.teal.opacity(0.16));Image(systemName:user ? "person.fill" : "sparkles").font(.system(size:size*0.43,weight:.medium)).foregroundStyle(user ? Color.blue : Color.teal)}}
        }.frame(width:size,height:size).clipShape(Circle())
    }
}
func messageTimestamp(_ timestamp:Double,now:Date = Date(),calendar:Calendar = .current)->String {
    let date = Date(timeIntervalSince1970:timestamp/1000)
    let formatter = DateFormatter();formatter.calendar = calendar;formatter.timeZone = calendar.timeZone
    formatter.locale = Locale(identifier:"en_US_POSIX")
    formatter.dateFormat = calendar.isDate(date,inSameDayAs:now) ? "HH:mm" : "yyyy-MM-dd HH:mm"
    return formatter.string(from:date)
}
func userBubbleWidth(_ text:String,availableWidth:CGFloat = .infinity)->CGFloat {
    let plain = String(inline(text.isEmpty ? "Attachment" : text).characters)
    let font = NSFont.systemFont(ofSize:14,weight:.medium)
    let width = plain.components(separatedBy:"\n").map {($0 as NSString).size(withAttributes:[.font:font]).width}.max() ?? 0
    // Reserve the opposite gutter, avatar and HStack spacing.
    return min(max(0,availableWidth-134),max(160,ceil(width)+40))
}
struct MessageBubble: View {
    @ObservedObject var client:Client
    let message:ChatMessage
    var streaming = false
    var availableWidth:CGFloat = 600
    var isUser:Bool {message.role == "user"}
    var body:some View {
        HStack(alignment:.top,spacing:10) {
            if isUser {Spacer(minLength:80)} else {Avatar(image:client.agentAvatar,user:false)}
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:6) {
                    Spacer(minLength:0)
                    if let timestamp = message.timestamp {
                        TimelineView(.periodic(from:.now,by:60)) {context in
                            Text(messageTimestamp(timestamp,now:context.date)).font(.system(size:12,weight:.medium)).foregroundStyle(Color(red:0.55,green:0.66,blue:0.76))
                        }
                    }
                }.frame(height:16)
                if message.role == "tool" {
                    ToolDisclosure(text:message.text,verbose:message.autoExpand)
                } else if isUser {
                    InlineText(text:message.text.isEmpty ? "Attachment" : message.text,font:.systemFont(ofSize:14)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                } else {MarkdownView(text:message.text,verbose:message.autoExpand)}
                ForEach(client.attachments.filter {message.mediaSources.contains($0.source)}) {item in
                    AttachmentView(client:client,item:item)
                }
            }
            .padding(.horizontal,16).padding(.vertical,12)
            .frame(width:isUser ? userBubbleWidth(message.text,availableWidth:availableWidth) : nil,alignment:.leading)
            .frame(maxWidth:isUser ? nil : .infinity,alignment:.leading)
            .background(isUser ? Color.accentColor.opacity(0.13) : Color(nsColor:.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).strokeBorder(Color.primary.opacity(0.04)))
            .contextMenu {Button("Copy message") {copyText(message.text)}}
            if isUser {Avatar(image:client.userAvatar,user:true)} else {Spacer(minLength:0).frame(width:40)}
        }.frame(maxWidth:.infinity)
    }
}
final class SessionTable:NSTableView {
    var focusOnMount = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if focusOnMount, window != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else {return}
                window.makeFirstResponder(self)
            }
        }
    }
    override func becomeFirstResponder()->Bool {
        let accepted = super.becomeFirstResponder()
        if accepted && selectedRow < 0 && numberOfRows > 0 {
            selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
            scrollRowToVisible(0)
        }
        return accepted
    }
    var filterInput:((String)->Void)?
    var openSelected:(()->Void)?
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override func keyDown(with event:NSEvent) {
        if event.keyCode == 36 {openSelected?();return}
        if let filterInput, event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            if event.keyCode == 51 {filterInput("\u{8}");return}
            if let chars = event.characters, !chars.isEmpty, chars.unicodeScalars.allSatisfy({$0.value >= 32 && $0.value < 0xF700}) {filterInput(chars);return}
        }
        super.keyDown(with:event)
    }
}
final class PickerSearchField:NSTextField {
    func focusList()->Bool {
        func findTable(_ view:NSView)->SessionTable? {
            if let table = view as? SessionTable {return table}
            for child in view.subviews {if let table = findTable(child) {return table}}
            return nil
        }
        guard let window, let root = window.contentView, let table = findTable(root) else {return false}
        return window.makeFirstResponder(table)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {return}
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else {return}
            window.makeFirstResponder(self)
            func findTable(_ view:NSView)->SessionTable? {
                if let table = view as? SessionTable {return table}
                for child in view.subviews {if let table = findTable(child) {return table}}
                return nil
            }
            if let root = window.contentView, let table = findTable(root) {self.nextKeyView = table}
        }
    }
}
struct PickerSearch:NSViewRepresentable {
    @Binding var text:String
    var placeholder = "Find a conversation"
    class Coordinator:NSObject,NSTextFieldDelegate {
        var parent:PickerSearch
        init(_ parent:PickerSearch) {self.parent = parent}
        func control(_ control:NSControl,textView:NSTextView,doCommandBy commandSelector:Selector)->Bool {
            if [#selector(NSResponder.insertTab(_:)),#selector(NSResponder.moveDown(_:)),#selector(NSResponder.moveUp(_:))].contains(commandSelector), let field = control as? PickerSearchField {
                return field.focusList()
            }
            return false
        }
        func controlTextDidChange(_ notification:Notification) {
            if let field = notification.object as? NSTextField {parent.text = field.stringValue}
        }
    }
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeNSView(context:Context)->PickerSearchField {
        let field = PickerSearchField(string:text)
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel;field.delegate = context.coordinator
        field.font = .systemFont(ofSize:14)
        return field
    }
    func updateNSView(_ field:PickerSearchField,context:Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        if field.stringValue != text {field.stringValue = text}
    }
}
struct SessionPicker:NSViewRepresentable {
    let rows:[SessionRow]
    @Binding var selection:String?
    var onOpen:(String)->Void
    var onType:((String)->Void)? = nil
    var focusOnMount = false
    class Coordinator:NSObject,NSTableViewDataSource,NSTableViewDelegate {
        var parent:SessionPicker
        var rows:[SessionRow] = []
        var updating = false
        init(_ parent:SessionPicker) {self.parent = parent}
        func numberOfRows(in tableView:NSTableView)->Int {rows.count}
        func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
            let id = NSUserInterfaceItemIdentifier("session")
            let cell = (tableView.makeView(withIdentifier:id,owner:nil) as? NSTableCellView) ?? NSTableCellView()
            if cell.identifier == nil {
                cell.identifier = id
                let title = NSTextField(labelWithString:"");title.font = .systemFont(ofSize:14,weight:.semibold);title.lineBreakMode = .byTruncatingTail
                let subtitle = NSTextField(labelWithString:"");subtitle.font = .systemFont(ofSize:11);subtitle.textColor = .secondaryLabelColor;subtitle.lineBreakMode = .byTruncatingTail
                title.tag = 1;subtitle.tag = 2
                cell.addSubview(title);cell.addSubview(subtitle);cell.textField = title
                for v in [title,subtitle] {v.translatesAutoresizingMaskIntoConstraints = false}
                NSLayoutConstraint.activate([title.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:14),title.trailingAnchor.constraint(equalTo:cell.trailingAnchor,constant:-14),title.topAnchor.constraint(equalTo:cell.topAnchor,constant:10),
                    subtitle.leadingAnchor.constraint(equalTo:title.leadingAnchor),subtitle.trailingAnchor.constraint(equalTo:title.trailingAnchor),subtitle.topAnchor.constraint(equalTo:title.bottomAnchor,constant:5)])
            }
            (cell.viewWithTag(1) as? NSTextField)?.stringValue = rows[row].name
            (cell.viewWithTag(2) as? NSTextField)?.stringValue = rows[row].model
            return cell
        }
        func tableViewSelectionDidChange(_ notification:Notification) {
            guard !updating, let table = notification.object as? NSTableView else {return}
            parent.selection = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
        }
        @objc func open(_ table:NSTableView) {
            guard rows.indices.contains(table.selectedRow) else {return}
            parent.onOpen(rows[table.selectedRow].id)
        }
    }
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeNSView(context:Context)->NSScrollView {
        let scroll = NSScrollView();scroll.hasVerticalScroller = true;scroll.borderType = .noBorder
        let table = SessionTable();let column = NSTableColumn(identifier:NSUserInterfaceItemIdentifier("session"))
        table.focusOnMount = focusOnMount
        table.addTableColumn(column);table.headerView = nil;table.rowHeight = 62;table.style = .inset
        table.autoresizingMask = [.width];table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle;table.allowsMultipleSelection = false
        table.delegate = context.coordinator;table.dataSource = context.coordinator;table.target = context.coordinator;table.doubleAction = #selector(Coordinator.open(_:))
        table.openSelected = { [weak table,weak coordinator = context.coordinator] in if let table = table {coordinator?.open(table)} }
        scroll.documentView = table;return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let table = scroll.documentView as? SessionTable else {return}
        table.filterInput = onType
        let c = context.coordinator;c.parent = self;c.updating = true
        if c.rows != rows {c.rows = rows;table.reloadData()}
        if let id = selection, let i = rows.firstIndex(where:{$0.id == id}) {
            if table.selectedRow != i {table.selectRowIndexes(IndexSet(integer:i),byExtendingSelection:false);table.scrollRowToVisible(i)}
        } else if table.selectedRow != -1 {table.deselectAll(nil)}
        c.updating = false
    }
}
struct ChoiceSheet:View {
    @ObservedObject var client:Client
    let kind:String
    @State private var query = ""
    @State private var selection:String?
    var options:[String] {kind == "model" ? client.modelOptions : client.thinkingOptions}
    var currentChoice:String? {
        let current = kind == "model" ? client.model : client.thinking
        if options.contains(current) {return current}
        let matches = options.filter {$0.hasSuffix("/" + current)}
        return matches.count == 1 ? matches.first : nil
    }
    var filtered:[String] {options.filter {query.isEmpty || $0.localizedCaseInsensitiveContains(query)}}
    func choose(_ value:String) {
        client.command((kind == "model" ? "/model " : "/think ") + value)
        client.choiceKind = nil;client.composerFocusRequest += 1
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Text(kind == "model" ? "Model" : "Thinking").font(.title2)
            if kind == "model" {PickerSearch(text:$query,placeholder:"Find a model").frame(height:26)}
            SessionPicker(rows:filtered.map {SessionRow(id:$0,name:$0,model:"")},selection:$selection,onOpen:choose,onType:kind == "model" ? {chars in
                if chars == "\u{8}" {if !query.isEmpty {query.removeLast()}} else {query += chars}
            } : nil,focusOnMount:kind != "model").frame(height:320)
            HStack {
                Text(filtered.isEmpty ? "No matches" : (kind == "model" ? "Type to filter · ↑ ↓ · Enter" : "↑ ↓ · Enter")).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {client.choiceKind = nil;client.composerFocusRequest += 1}.keyboardShortcut(.cancelAction)
                Button("Select") {if let value = selection ?? filtered.first {choose(value)}}.keyboardShortcut(.defaultAction).disabled(filtered.isEmpty)
            }
        }.padding(24).frame(width:620)
        .onAppear {selection = currentChoice ?? filtered.first}
        .onChange(of:query) {_,_ in selection = filtered.first}
        .onChange(of:options) {_,_ in if query.isEmpty {selection = currentChoice ?? selection ?? filtered.first} else if !filtered.contains(selection ?? "") {selection = filtered.first}}
    }
}
struct EmojiKeyCapture:NSViewRepresentable {
    var owner:Client
    var handler:(NSEvent)->Bool
    class Capture:NSView {
        weak var owner:Client?
        var handler:((NSEvent)->Bool)?
        var monitor:Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {NSEvent.removeMonitor(monitor);self.monitor = nil}
            guard window != nil else {return}
            monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
                guard let self, let owner = self.owner, owner.showingEmoji else {return event}
                // A SwiftUI popover may remain non-key: keystrokes still target
                // its parent composer window. Accept that window, never another chat.
                guard event.window === self.window || (owner.window != nil && event.window === owner.window) else {return event}
                return self.handler?(event) == true ? nil : event
            }
        }
        deinit {if let monitor {NSEvent.removeMonitor(monitor)}}
    }
    func makeNSView(context:Context)->Capture {let view = Capture();view.owner = owner;view.handler = handler;return view}
    func updateNSView(_ view:Capture,context:Context) {view.owner = owner;view.handler = handler}
}
struct EmojiPicker:View {
    @ObservedObject var client:Client
    var category:Int {get {client.emojiCategory} nonmutating set {client.emojiCategory = newValue}}
    var selected:Int {get {client.emojiSelection} nonmutating set {client.emojiSelection = newValue}}
    let groups:[[String]] = [
        ["🙂","😀","😄","😁","😂","🤣","🥹","😊","🥰","😍","😘","😎","🤔","🙃","😉","😅","🥲","😭","😴","😇","🤗","🤭","🫠","😏","😔","😮","😳","🥺","😡","🤯","🤓","👻"],
        ["❤️","🖤","🤍","💙","💜","💚","💛","🧡","🩷","💖","💕","💋","💔","❣️","💞","💘"],
        ["👍","👎","👏","🙌","🫶","🙏","🤝","✌️","🤞","💪","👋","👌","🤌","🫡","☝️","👐"],
        ["🐱","🐈","🐶","🦊","🐻","🐼","🐦","🦋","🌸","🌹","🌿","🌲","☀️","🌙","⭐","❄️","🌧️","🌈","🔥","✨","⚡","🌊","🍀","🌻"],
        ["☕","🍵","🍷","🥂","🍺","🍫","🍰","🍓","🍒","🍕","🎉","🎁","🎵","🎧","🎬","🎮","💻","⚙️","🔧","🚀","✅","❌","⚠️","💡"]
    ]
    func handleKey(_ event:NSEvent)->Bool {
        guard event.modifierFlags.intersection([.command,.control,.option]).isEmpty else {return false}
        switch event.keyCode {
        case 123: selected = max(0,selected-1)
        case 124: selected = min(groups[category].count-1,selected+1)
        case 126: selected = max(0,selected-8)
        case 125: selected = min(groups[category].count-1,selected+8)
        case 48: category = (category + (event.modifierFlags.contains(.shift) ? groups.count-1 : 1)) % groups.count;selected = 0
        case 36,76: client.insertEmoji(groups[category][selected],closePicker:true)
        case 53: client.returnToChat()
        default:return false
        }
        return true
    }
    var body:some View {
        VStack(spacing:12) {
            HStack {Text("Emoji").font(.headline);Spacer();Button {client.showingEmoji = false} label:{Image(systemName:"xmark")}.buttonStyle(.plain)}
            HStack {ForEach(0..<groups.count,id:\.self) {index in
                Button(groups[index][0]) {category = index;selected = 0}.font(.title2).buttonStyle(.plain)
                    .padding(6).background(category == index ? Color.accentColor.opacity(0.18) : Color.clear).cornerRadius(8)
            }}
            ScrollViewReader {proxy in
                ScrollView {LazyVGrid(columns:Array(repeating:GridItem(.flexible()),count:8),spacing:8) {
                    ForEach(Array(groups[category].enumerated()),id:\.offset) {index,emoji in
                        Button(emoji) {selected = index;client.insertEmoji(emoji,closePicker:false)}
                            .font(.system(size:25)).buttonStyle(.plain).frame(width:32,height:34)
                            .background(selected == index ? Color(red:17.0/255,green:17.0/255,blue:17.0/255) : Color.clear)
                            .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(selected == index ? Color.gray.opacity(0.7) : Color.clear,lineWidth:1))
                            .clipShape(RoundedRectangle(cornerRadius:6)).id(index)
                    }
                }}.frame(height:190)
                .onChange(of:selected) {_,value in proxy.scrollTo(value)}
                .onChange(of:category) {_,_ in proxy.scrollTo(0)}
            }
            Text("← ↑ ↓ → Select · Tab Category · Enter Insert · Esc Close").font(.system(size:10)).foregroundStyle(.secondary)
        }.padding(14).frame(width:330).background(EmojiKeyCapture(owner:client,handler:handleKey))
    }
}
struct StatusBadge:View {
    let label:String
    let value:String
    var body:some View {
        HStack(spacing:5) {Text(label).foregroundStyle(.secondary);Text(value).fontWeight(.medium)}
            .font(.system(size:12)).padding(.horizontal,9).padding(.vertical,4)
            .background(Color.accentColor.opacity(0.09)).clipShape(Capsule())
    }
}
struct ChatStatus:View {
    @ObservedObject var client:Client
    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:10) {
                Button {client.openChoice("model")} label: {
                    Label(client.model,systemImage:"cpu").font(.system(size:13,weight:.semibold)).lineLimit(1).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Choose model · F2").accessibilityLabel("Choose model: "+client.model)
                Spacer(minLength:8)
                Label(client.context,systemImage:"text.alignleft").font(.system(size:12)).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing:6) {
                Button {client.openChoice("thinking")} label: {
                    StatusBadge(label:"think",value:client.thinking).contentShape(Capsule())
                }.buttonStyle(.plain).help("Choose thinking level · F3").accessibilityLabel("Thinking: "+client.thinking)
                Button {client.send(["action":"cycleReasoning"])} label: {
                    StatusBadge(label:"reas",value:client.reasoning).contentShape(Capsule())
                }.buttonStyle(.plain).help("Cycle reasoning · F4").accessibilityLabel("Reasoning: "+client.reasoning)
                Button {client.toggleVerbose()} label: {
                    StatusBadge(label:"",value:client.verbose ? "verb" : "noverb").contentShape(Capsule())
                }.buttonStyle(.plain).help("Toggle verbose · F5").accessibilityLabel(client.verbose ? "Verbose on" : "Verbose off")
                Spacer(minLength:8)
                Text(client.quota).font(.system(size:12)).monospacedDigit().foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if !client.notice.isEmpty {Text(client.notice).font(.system(size:12)).foregroundStyle(.secondary).lineLimit(1)}
        }.padding(10).background(Color(nsColor:.controlBackgroundColor).opacity(0.7)).clipShape(RoundedRectangle(cornerRadius:10))
    }
}
// Set the initial editor height once; later divider drags remain entirely native.
struct InitialComposerSize:NSViewRepresentable {
    let client:Client
    class Probe:NSView {
        weak var client:Client?
        var initialized = false
        var attempts = 0
        override func viewDidMoveToWindow() {super.viewDidMoveToWindow();schedule()}
        func schedule() {
            guard window != nil, !initialized, attempts < 5 else {return}
            attempts += 1
            DispatchQueue.main.async { [weak self] in self?.applyInitialSize() }
        }
        func applyInitialSize() {
            guard !initialized, window != nil else {return}
            var parent = superview
            while let view = parent, !(view is NSSplitView) {parent = view.superview}
            guard let split = parent as? NSSplitView, split.arrangedSubviews.count == 2,
                  let editor = client?.composerView?.enclosingScrollView, editor.bounds.height > 0 else {schedule();return}
            split.layoutSubtreeIfNeeded()
            let lower = split.arrangedSubviews[1]
            let desiredLower = lower.frame.height - editor.frame.height + 82
            initialized = true
            split.setPosition(max(160,split.bounds.height-split.dividerThickness-desiredLower),ofDividerAt:0)
        }
    }
    func makeNSView(context:Context)->Probe {let probe = Probe();probe.client = client;return probe}
    func updateNSView(_ view:Probe,context:Context) {view.client = client;if !view.initialized {view.schedule()}}
}
struct ChatContentHeight:PreferenceKey {
    static var defaultValue:CGFloat = 0
    static func reduce(value:inout CGFloat,nextValue:()->CGFloat) {value = max(value,nextValue())}
}
enum ChatShortcut: UInt16, CaseIterable {
    case model = 120, think = 99, reasoning = 118, verbose = 96, attach = 97, emoji = 98, stop = 100

    var title:String {
        switch self {
        case .model: "F2 Model"
        case .think: "F3 Think"
        case .reasoning: "F4 Reas"
        case .verbose: "F5 Verbose"
        case .attach: "F6 Attach"
        case .emoji: "F7 Emoji"
        case .stop: "F8 Stop"
        }
    }

    func perform(_ client:Client) {
        switch self {
        case .model: client.openChoice("model")
        case .think: client.openChoice("thinking")
        case .reasoning: client.send(["action":"cycleReasoning"])
        case .verbose: client.toggleVerbose()
        case .attach: client.chooseAttachment()
        case .emoji: client.showingEmoji.toggle()
        case .stop: if client.working {client.send(["action":"cancel"])}
        }
    }
}

struct ShortcutBar: View {
    @ObservedObject var client:Client
    var body:some View {
        HStack(spacing:6) {
            ForEach(ChatShortcut.allCases,id:\.self) { shortcut in
                Button(shortcut.title) {shortcut.perform(client)}
                    .disabled(shortcut == .stop && !client.working)
            }
        }
        .buttonStyle(.bordered).controlSize(.small).font(.system(size:11))
        .disabled(client.showingPicker || client.selected == nil || client.choiceKind != nil)
        .frame(maxWidth:.infinity,alignment:.center)
    }
}

struct MainView: View {
    @ObservedObject var client:Client
    @State private var search = ""
    @State private var pickerSelection:String?
    @State private var find = ""
    @State private var follow = true
    @State private var unread = false
    @State private var atBottom = true
    @FocusState private var findFocus:Bool
    var options:[String] { Array(Set([client.model]+client.models)).sorted() }
    var filtered:[SessionRow] {client.sessions.filter {search.isEmpty || ($0.name+" "+$0.id).localizedCaseInsensitiveContains(search)}}
    var body:some View {
        Group {
            if client.showingPicker || client.selected == nil {picker}
            else {conversation}
        }
        .onChange(of:client.returnToChatRequest) {_,_ in find = "";findFocus = false}
        .sheet(isPresented:Binding(get:{client.choiceKind != nil},set:{if !$0 {client.choiceKind = nil}})) {
            ChoiceSheet(client:client,kind:client.choiceKind ?? "model")
        }
        .onDrop(of:[UTType.fileURL],isTargeted:nil) { providers in
            guard client.selected != nil, let p = providers.first else {return false}
            _ = p.loadObject(ofClass:URL.self) {url,_ in if let url = url {DispatchQueue.main.async {client.attach(url.path)}}}
            return true
        }
        .background {
            HStack {
                Button("") {findFocus = true}.keyboardShortcut("f",modifiers:.command)
            }.hidden()
        }
    }
    var picker:some View {
        VStack(spacing:20) {
            HStack(spacing:14) {
                Avatar(image:client.agentAvatar,user:false,size:52)
                VStack(alignment:.leading,spacing:5) {Text("Your conversations").font(.title.bold());Text(client.connection).font(.caption).foregroundStyle(.secondary)}
                Spacer()
                Button {client.send(["action":"refresh"])} label:{Image(systemName:"arrow.clockwise")}.help("Refresh sessions")
            }
            PickerSearch(text:$search).frame(height:26)
            SessionPicker(rows:filtered,selection:$pickerSelection,onOpen:{client.select($0)})
                .clipShape(RoundedRectangle(cornerRadius:12))
            HStack {
                Button("New conversation",systemImage:"plus") {client.send(["action":"new"])}
                Spacer()
                if let key = client.selected {Button("Return to chat") {client.select(key)}}
                Button("Open conversation") {if let key = pickerSelection ?? filtered.first?.id {client.select(key)}}
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(filtered.isEmpty)
            }
            Text(client.notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }.padding(36).frame(minWidth:640,maxWidth:900,maxHeight:.infinity)
        .frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(nsColor:.windowBackgroundColor))
    }
    var conversation:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Avatar(image:client.agentAvatar,user:false,size:38)
                VStack(alignment:.leading,spacing:3) {
                    Text(client.sessions.first(where:{$0.id == client.selected})?.name ?? "Conversation").font(.headline).lineLimit(1)
                    HStack(spacing:5) {
                        Circle().fill(client.connection.hasPrefix("CONNECTED") ? Color.green : Color.orange).frame(width:6,height:6)
                        Text(client.connection + (client.working ? " · Working…" : "")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                };Spacer()
                TextField("Search this chat",text:$find).textFieldStyle(.roundedBorder).frame(width:190).focused($findFocus)
            }.padding(.horizontal,22).padding(.vertical,14)
            Divider()
            VSplitView {
            GeometryReader { viewport in
            ScrollViewReader {proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        ForEach(client.displayMessages.filter {find.isEmpty || $0.text.localizedCaseInsensitiveContains(find)}) {message in
                            MessageBubble(client:client,message:message,streaming:message.streaming,availableWidth:max(0,viewport.size.width-48))
                        }
                        Color.clear.frame(height:1).id("bottom")
                    }.padding(24).background(ScrollObserver(reading:{follow = false},reachedBottom:{follow = true;unread = false},bottomChanged:{atBottom = $0},keyboardBlocked:{client.showingEmoji || client.choiceKind != nil},followsBottom:{follow}))
                }.background(Color(nsColor:.underPageBackgroundColor).opacity(0.45))
                .onChange(of:client.displayMessages) {_,_ in if !follow {unread = true}}
                .onChange(of:client.scrollToLatestRequest) {_,_ in
                    follow = true;unread = false;atBottom = true
                    var transaction = Transaction();transaction.disablesAnimations = true
                    withTransaction(transaction) {proxy.scrollTo("bottom",anchor:.bottom)}
                }
                .onChange(of:client.selected) {_,_ in follow = true;unread = false;proxy.scrollTo("bottom",anchor:.bottom)}
                .overlay(alignment:.bottomTrailing) {
                    if !atBottom && !follow {
                        Button {follow = true;unread = false;atBottom = true;proxy.scrollTo("bottom",anchor:.bottom)} label:{Label("Latest messages",systemImage:"arrow.down")}
                            .buttonStyle(.borderedProminent).clipShape(Capsule()).padding(18).transition(.identity)
                    }
                }
            }
            }.frame(minHeight:160)
            VStack(alignment:.leading,spacing:9) {
                ChatStatus(client:client)
                Composer(client:client).frame(minHeight:60,maxHeight:.infinity).clipShape(RoundedRectangle(cornerRadius:12))
                HStack(spacing:12) {
                    Spacer()
                    if client.working {Button("Stop") {client.send(["action":"cancel"])}.help("Stop · F8")}
                    Button {client.chooseAttachment()} label:{Image(systemName:"plus.circle")}.buttonStyle(.borderless).font(.title3).help("Attach · F6")
                    Button {client.showingEmoji.toggle()} label:{Image(systemName:"face.smiling")}.buttonStyle(.borderless).font(.title3).help("Emoji · F7")
                        .popover(isPresented:$client.showingEmoji,arrowEdge:.top) {EmojiPicker(client:client)}
                    Button {follow = true;client.submit()} label:{Image(systemName:"arrow.up").font(.headline).frame(width:24,height:24)}
                        .buttonStyle(.borderedProminent).clipShape(Circle()).help("Send")
                        .disabled(!client.connection.hasPrefix("CONNECTED"))
                }
                ShortcutBar(client:client)
            }.padding(.horizontal,22).padding(.vertical,12).frame(minHeight:220,idealHeight:260)
                .background(InitialComposerSize(client:client))
            }
        }.frame(minWidth:640)
    }
}
final class App: NSObject,NSApplicationDelegate,NSWindowDelegate,NSMenuDelegate,NSMenuItemValidation {
    var client = Client()
    var returningToLogin = false
    var window:NSWindow!
    var stopMonitor:Any?
    var clients:[Int:Client] = [:]
    var chatWindows:[NSWindow] = []
    var launchArguments:[String] = []
    var launchEnvironment:[String:String] = [:]
    var windowMenu = NSMenu(title:"Window")
    var testing = false
    var activeClient:Client? {
        guard let focused = NSApp.keyWindow ?? NSApp.mainWindow else {return nil}
        return clients[(focused.sheetParent ?? focused).windowNumber]
    }
    @discardableResult func createWindow(_ model:Client)->NSWindow {
        let w = NSWindow(contentRect:NSRect(x:0,y:0,width:1200,height:850),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        w.isReleasedWhenClosed = false;w.delegate = self
        w.title = "Veyterm · Conversations";w.minSize = NSSize(width:850,height:600)
        w.tabbingMode = .disallowed
        clients[w.windowNumber] = model;chatWindows.append(w);model.window = w
        w.contentView = NSHostingView(rootView:MainView(client:model))
        if chatWindows.count == 1 {w.setFrameAutosaveName("VeytermNativeMain");w.center()}
        else if let previous = chatWindows.dropLast().last {w.cascadeTopLeft(from:NSPoint(x:previous.frame.minX+28,y:previous.frame.maxY-28))}
        w.makeKeyAndOrderFront(nil);rebuildWindowMenu()
        return w
    }
    @objc func disconnect(_ sender:Any?) {
        guard !returningToLogin, !chatWindows.isEmpty else {return}
        returningToLogin = true
        for w in chatWindows {w.close()}
        launchArguments.removeAll()
        launchEnvironment.removeAll()
        window = nil
        client = Client()
        Task { @MainActor in
            defer {self.returningToLogin = false}
            do {try await self.finishLaunch(manual:true)}
            catch {NSApp.terminate(nil)}
        }
    }
    @objc func newWindow(_ sender:Any?) {
        guard !chatWindows.isEmpty, !returningToLogin else {return}
        let model = Client();model.agentAvatar = client.agentAvatar;model.userAvatar = client.userAvatar
        createWindow(model)
        if !testing {model.start(arguments:Self.pickerArguments(launchArguments),environment:launchEnvironment)}
    }
    static func pickerArguments(_ arguments:[String])->[String] {
        var result:[String] = [];var skip = false
        for arg in arguments {
            if skip {skip = false;continue}
            if arg == "--session" || arg == "-s" {skip = true;continue}
            if arg.hasPrefix("--session=") || (arg.hasPrefix("-s") && !arg.hasPrefix("--") && arg.count > 2) {continue}
            result.append(arg)
        }
        return result
    }
    @objc func selectModel(_ sender:Any?) {activeClient?.openChoice("model")}
    @objc func selectThinking(_ sender:Any?) {activeClient?.openChoice("thinking")}
    @objc func cycleReasoning(_ sender:Any?) {activeClient?.send(["action":"cycleReasoning"])}
    @objc func saveTranscript(_ sender:Any?) {activeClient?.saveTranscript()}
    @objc func closeWindow(_ sender:Any?) {NSApp.keyWindow?.performClose(sender)}
    @objc func activateWindow(_ sender:NSMenuItem) {
        guard let w = sender.representedObject as? NSWindow else {return}
        if w.isMiniaturized {w.deminiaturize(nil)}
        w.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification:Notification) {
        guard let w = notification.object as? NSWindow, let model = clients.removeValue(forKey:w.windowNumber) else {return}
        chatWindows.removeAll {$0 === w};model.close();w.contentView = nil;rebuildWindowMenu()
        if chatWindows.isEmpty && !returningToLogin && !testing {NSApp.terminate(nil)}
    }
    func windowDidBecomeKey(_ notification:Notification) {rebuildWindowMenu()}
    func rebuildWindowMenu() {
        windowMenu.removeAllItems()
        windowMenu.addItem(withTitle:"Minimize",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windowMenu.addItem(withTitle:"Zoom",action:#selector(NSWindow.performZoom(_:)),keyEquivalent:"")
        windowMenu.addItem(NSMenuItem.separator())
        for (index,w) in chatWindows.enumerated() {
            let item = NSMenuItem(title:w.title,action:#selector(activateWindow(_:)),keyEquivalent:index < 9 ? String(index+1) : "")
            item.target = self;item.representedObject = w;item.state = w.isKeyWindow ? .on : .off
            windowMenu.addItem(item)
        }
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(withTitle:"Bring All to Front",action:#selector(NSApplication.arrangeInFront(_:)),keyEquivalent:"")
    }
    func menuNeedsUpdate(_ menu:NSMenu) {if menu === windowMenu {rebuildWindowMenu()}}
    func validateMenuItem(_ item:NSMenuItem)->Bool {
        if [#selector(selectModel(_:)),#selector(selectThinking(_:)),#selector(cycleReasoning(_:)),#selector(saveTranscript(_:))].contains(item.action) {
            guard let model = activeClient else {return false}
            if item.action == #selector(cycleReasoning(_:)) {item.title = "Reasoning: " + model.reasoning}
            return model.selected != nil && !model.showingPicker && model.choiceKind == nil
        }
        if item.action == #selector(disconnect(_:)) || item.action == #selector(newWindow(_:)) {
            return !returningToLogin && !chatWindows.isEmpty
        }
        if item.action == #selector(closeWindow(_:)) {return NSApp.keyWindow != nil}
        return true
    }
    func handleStopKey(_ event:NSEvent)->NSEvent? {
        if event.keyCode == 53 && event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty {
            var owner = event.window
            while let current = owner, clients[current.windowNumber] == nil {owner = current.sheetParent ?? current.parent}
            if let owner, let model = clients[owner.windowNumber] {
                if !event.isARepeat {model.returnToChat()}
                return nil
            }
        }
        guard let eventWindow = event.window, let client = clients[eventWindow.windowNumber],
              let shortcut = ChatShortcut(rawValue:event.keyCode),
              event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
              !client.showingPicker, client.selected != nil, client.choiceKind == nil else {return event}
        if !event.isARepeat {shortcut.perform(client)}
        return nil
    }
    func applicationDidFinishLaunching(_ notification:Notification) {
        NSApp.setActivationPolicy(.regular)
        if let icon = Bundle.main.url(forResource:"Veyterm",withExtension:"icns"), let image = NSImage(contentsOf:icon) {
            NSApp.applicationIconImage = image
        }
        let menu = NSMenu(); let appItem = NSMenuItem();menu.addItem(appItem)
        let appMenu = NSMenu(title:"Veyterm");appItem.submenu = appMenu
        func action(_ title:String,_ selector:Selector,_ key:String = "") {
            let item = NSMenuItem(title:title,action:selector,keyEquivalent:key);item.target = self;appMenu.addItem(item)
        }
        action("New Window",#selector(newWindow(_:)),"n")
        action("Close Window",#selector(closeWindow(_:)),"w")
        appMenu.addItem(NSMenuItem.separator())
        action("Model…",#selector(selectModel(_:)))
        action("Thinking…",#selector(selectThinking(_:)))
        action("Reasoning",#selector(cycleReasoning(_:)))
        action("Save Transcript…",#selector(saveTranscript(_:)))
        appMenu.addItem(NSMenuItem.separator())
        action("Disconnect",#selector(disconnect(_:)))
        appMenu.addItem(withTitle:"Quit Veyterm",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let editItem = NSMenuItem();menu.addItem(editItem);let edit = NSMenu(title:"Edit");editItem.submenu = edit
        edit.addItem(withTitle:"Undo",action:Selector(("undo:")),keyEquivalent:"z")
        edit.addItem(withTitle:"Cut",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"Paste",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        let windowsItem = NSMenuItem(title:"Window",action:nil,keyEquivalent:"");menu.addItem(windowsItem)
        windowsItem.submenu = windowMenu;windowMenu.delegate = self
        NSApp.mainMenu = menu;NSApp.windowsMenu = windowMenu
        stopMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in self?.handleStopKey(event) }
        NSApp.activate(ignoringOtherApps:true)
        let manual = NSEvent.modifierFlags.contains(.shift)
        Task { @MainActor in
            do {try await self.finishLaunch(manual:manual)}
            catch {NSApp.terminate(nil)}
        }
    }

    @MainActor private func finishLaunch(manual:Bool) async throws {
        var restored = false
        var args = returningToLogin ? [] : Array(CommandLine.arguments.dropFirst())
        var token = returningToLogin ? "" : (ProcessInfo.processInfo.environment["VEYTERM_TOKEN"] ?? "")
        if args.isEmpty {
            let previous = GatewayProfile.last()
            if let stored = try await previous.automaticToken(manual:manual) {
                restored = true
                args = previous.arguments
                token = stored
            } else {
                guard let profile = try await GatewayProfile.prompt(token:&token,restored:&restored) else {NSApp.terminate(nil);return}
                args = profile.arguments
            }
        }
        // Do not mount the picker or focus its search field behind a login dialog.
        window = createWindow(client)
        if args.first == "--link-cursor-test" {
            let view = LinkTextView(frame:NSRect(x:0,y:0,width:140,height:300))
            view.textContainerInset = .zero;view.textContainer?.lineFragmentPadding = 0
            view.textContainer?.containerSize = NSSize(width:140,height:1000)
            let text = NSMutableAttributedString(string:"Plain text\nhttps://example.com/long/link/path",attributes:[.font:NSFont.systemFont(ofSize:14)])
            text.addAttribute(.link,value:URL(string:"https://example.com/long/link/path")!,range:NSRange(location:11,length:text.length-11))
            view.textStorage?.setAttributedString(text)
            view.resetCursorRects()
            precondition(!view.linkCursorRects.isEmpty)
            precondition(view.linkCursorRects.allSatisfy {$0.minY >= 14})
            let narrow = view.layoutManager!.usedRect(for:view.textContainer!).height
            view.setFrameSize(NSSize(width:700,height:300))
            view.textContainer?.containerSize = NSSize(width:700,height:1000)
            view.resetCursorRects()
            let wide = view.layoutManager!.usedRect(for:view.textContainer!).height
            precondition(wide < narrow)
            precondition(inline("[test](https://example.com)").runs.contains {$0.link != nil})
            print("PASS: link-only cursor rectangles, wrapped links, resize layout, Markdown links")
            NSApp.terminate(nil);return
        }
        if args.first == "--code-layout-test" {
            func height(_ code:String, width:CGFloat) -> CGFloat {
                let text = "Before\n```toml\n" + code + "\n```\nAfter"
                let host = NSHostingView(rootView:MarkdownView(text:text).frame(width:width).fixedSize(horizontal:false,vertical:true))
                host.frame = NSRect(x:0,y:0,width:width,height:2000)
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            for width:CGFloat in [280,850] {
                let one = height("[auth]",width:width)
                let two = height("[auth]\nacl = \"acl.toml\"",width:width)
                let many = height(Array(repeating:"line",count:12).joined(separator:"\n"),width:width)
                let long = height(String(repeating:"x",count:300)+"\nend",width:width)
                print("width",width,"heights",one,two,many,long)
                guard one > 0, two >= one + 10, many >= two + 100, long >= two, long <= two + 24 else { exit(1) }
            }
            exit(0)
        }
        if args.first == "--self-test" {testing = true;selfTest();return}
        if args.first == "--window-close-test" {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {self.window.performClose(nil)}
            return
        }
        var env = ProcessInfo.processInfo.environment
        if let profile = GatewayProfile(args) {
            if token.isEmpty {
                token = try await profile.savedToken() ?? ""
                restored = !token.isEmpty
            }
            if !token.isEmpty {
                env["VEYTERM_TOKEN"] = token
                client.onConnected = { [token, restored] in
                    UserDefaults.standard.set(profile.arguments,forKey:GatewayProfile.key)
                    guard !restored else {return}
                    do {try profile.saveToken(token)} catch {
                        let alert = NSAlert()
                        alert.messageText = "Connected, but the token could not be saved."
                        alert.informativeText = error.localizedDescription
                        alert.runModal()
                    }
                }
            }
        }
        func avatarPath(_ flag:String)->String? {
            if let i = args.firstIndex(of:flag), i+1 < args.count {return args[i+1]}
            return args.first(where:{$0.hasPrefix(flag+"=")}).map{String($0.dropFirst(flag.count+1))}
        }
        if let path = avatarPath("--agent-avatar") {client.agentAvatar = NSImage(contentsOfFile:(path as NSString).expandingTildeInPath)}
        if let path = avatarPath("--user-avatar") {client.userAvatar = NSImage(contentsOfFile:(path as NSString).expandingTildeInPath)}
        launchArguments = args;launchEnvironment = env
        client.start(arguments:args,environment:env)
    }
    func testMultipleWindows()->[String:Bool] {
        var results:[String:Bool] = [:]
        func shortcut(_ key:String)->Bool {
            let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:NSApp.keyWindow?.windowNumber ?? 0,context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:0)!
            return NSApp.mainMenu?.performKeyEquivalent(with:event) == true
        }
        window.makeKeyAndOrderFront(nil)
        results["cmdNCreatesWindow"] = shortcut("n") && chatWindows.count == 2
        guard let second = chatWindows.last, second !== window, let secondClient = clients[second.windowNumber] else {return results}
        results["newWindowStartsAtPicker"] = secondClient.showingPicker && secondClient.selected == nil
        client.composer = "First draft";secondClient.composer = "Second draft"
        results["independentDrafts"] = client.composer == "First draft" && secondClient !== client
        results["cmd1ActivatesFirst"] = shortcut("1") && NSApp.keyWindow === window
        results["cmd2ActivatesSecond"] = shortcut("2") && NSApp.keyWindow === second
        secondClient.selected = "second";secondClient.showingPicker = false;secondClient.working = true
        let firstPipe = Pipe(),secondPipe = Pipe()
        client.input = firstPipe.fileHandleForWriting;secondClient.input = secondPipe.fileHandleForWriting
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:second.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:100)!
        _ = handleStopKey(event)
        try? firstPipe.fileHandleForWriting.close();try? secondPipe.fileHandleForWriting.close()
        results["f8OnlyActiveWindow"] = firstPipe.fileHandleForReading.readDataToEndOfFile().isEmpty && String(data:secondPipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8)?.contains("cancel") == true
        client.input = nil;secondClient.input = nil
        selectModel(nil)
        results["systemMenuTargetsActiveWindow"] = secondClient.choiceKind == "model" && client.choiceKind == nil
        secondClient.choiceKind = nil
        results["systemWindowMenuRegistered"] = NSApp.windowsMenu === windowMenu
        results["windowListHasBoth"] = windowMenu.items.filter {$0.target === self && $0.action == #selector(activateWindow(_:))}.count == 2
        let verbosePipe = Pipe();secondClient.input = verbosePipe.fileHandleForWriting
        func key(_ code:UInt16) {
            let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:second.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!
            _ = handleStopKey(event)
        }
        key(96);try? verbosePipe.fileHandleForWriting.close()
        results["f5LocalVerboseAction"] = String(data:verbosePipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8)?.contains("toggleVerbose") == true
        secondClient.input = nil
        key(98);results["f7EmojiPicker"] = secondClient.showingEmoji;secondClient.showingEmoji = false
        key(97);results["f6AttachmentPanel"] = secondClient.attachmentPanel != nil
        secondClient.attachmentPanel?.cancel(nil)
        if let sheet = second.attachedSheet {second.endSheet(sheet)}
        second.makeKeyAndOrderFront(nil)
        results["cmdWClosesOnlyCurrent"] = shortcut("w") && chatWindows.count == 1 && clients[window.windowNumber] === client && secondClient.closing && !client.closing
        results["newWindowDropsStartupSession"] = Self.pickerArguments(["host:443","--session","old","--tls-sha256","pin","-sold","--session=old"]) == ["host:443","--tls-sha256","pin"]
        window.makeKeyAndOrderFront(nil)
        return results
    }
    func selfTest() {
        let fixture = "# Native macOS\n\nuser › Test tables and links\n\n| Feature | State |\n|---|---|\n| Shared Rust | Ready |\n| Native views | Ready |\n\nhttps://example.com\n\n```rust\nlet native = true;\n```\n\n⚙ exec\n{ \"command\": \"cargo check\" }"
        client.apply(["type":"state","sessions":[["key":"fixture","name":"Native UI test","model":"fixture"]],"selected":"fixture","connection":"CONNECTED · offline fixture","text":fixture,"messages":[["type":"message","data":["role":"user","text":"Can you show a native table?"]],["type":"message","data":["role":"assistant","text":fixture,"media":["fixture:image","fixture:video"]]]],"live":"**Streaming** reply","working":true,"notice":"No Gateway calls in self-test.","model":"fixture","media":[]])
        let imageURL = URL(fileURLWithPath:"/tmp/veyterm-native-image.png")
        let image = NSImage(size:NSSize(width:240,height:140))
        image.lockFocus(); NSColor.systemTeal.setFill();NSRect(x:0,y:0,width:240,height:140).fill();image.unlockFocus()
        if let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:tiff), let png = bitmap.representation(using:.png,properties:[:]) {try? png.write(to:imageURL)}
        let videoURL = URL(fileURLWithPath:"/tmp/veyterm-native-video.mp4")
        client.attachments = [Attachment(id:0,name:"image.png",source:"fixture:image"), Attachment(id:1,name:"video.mp4",source:"fixture:video")]
        client.downloaded = [0:imageURL,1:videoURL]
        var results:[String:Bool] = [:]
        let draftProbe = Client()
        var conversationNotifications = 0
        var draftNotifications = 0
        let conversationSubscription = draftProbe.objectWillChange.sink {conversationNotifications += 1}
        let draftSubscription = draftProbe.composerState.objectWillChange.sink {draftNotifications += 1}
        let coordinator = Composer.Coordinator(draftProbe)
        let editor = InputTextView();editor.string = "Typing stays local 🙂"
        coordinator.textDidChange(Notification(name:NSText.didChangeNotification,object:editor))
        results["typingDoesNotInvalidateConversation"] = conversationNotifications == 0 && draftNotifications == 1 && draftProbe.composer == editor.string
        draftProbe.composer = ""
        results["programmaticDraftClearNotifiesEditorOnly"] = conversationNotifications == 0 && draftNotifications == 2 && draftProbe.composerState.text.isEmpty
        conversationSubscription.cancel();draftSubscription.cancel()

        let emojiClient = Client();emojiClient.showingEmoji = true
        let emojiWindow = NSWindow(contentRect:NSRect(x:0,y:0,width:358,height:320),styleMask:[.titled],backing:.buffered,defer:false)
        emojiWindow.isExcludedFromWindowsMenu = true;emojiWindow.isReleasedWhenClosed = false;emojiWindow.contentView = NSHostingView(rootView:EmojiPicker(client:emojiClient));emojiWindow.orderBack(nil)
        func emojiCapture(_ view:NSView)->EmojiKeyCapture.Capture? {
            if let capture = view as? EmojiKeyCapture.Capture {return capture}
            for child in view.subviews {if let capture = emojiCapture(child) {return capture}}
            return nil
        }
        func emojiKey(_ code:UInt16) {
            guard let root = emojiWindow.contentView, let capture = emojiCapture(root) else {return}
            let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:emojiWindow.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!
            _ = capture.handler?(event)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {emojiKey(124);emojiKey(125)}
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
            emojiKey(36)
            results["emojiCursorRemembered"] = emojiClient.emojiSelection == 9 && EmojiPicker(client:emojiClient).selected == 9
            results["emojiArrowsEnter"] = emojiClient.composer == "😍" && !emojiClient.showingEmoji
            emojiClient.composer = "";emojiClient.showingEmoji = true;emojiKey(48)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.45) {
            emojiKey(36)
            results["emojiTabCategory"] = emojiClient.composer == "❤️" && !emojiClient.showingEmoji
            emojiClient.composer = "";emojiClient.showingEmoji = true
            let focusBefore = emojiClient.composerFocusRequest
            emojiClient.insertEmoji("🙂",closePicker:false);emojiClient.insertEmoji("🐱",closePicker:false)
            results["emojiMouseKeepsPickerOpen"] = emojiClient.composer == "🙂🐱" && emojiClient.showingEmoji && emojiClient.composerFocusRequest == focusBefore
            emojiKey(53);results["emojiEscapeCloses"] = !emojiClient.showingEmoji
            emojiWindow.close()
        }
        // Real layout growth after a delayed preview must preserve bottom-follow,
        // but never drag a reader away from an earlier position.
        let scrollClient = Client()
        scrollClient.selected = "scroll-fixture";scrollClient.showingPicker = false
        scrollClient.messages = (0..<25).map {ChatMessage(id:"s-\($0)",role:"assistant",text:"Message \($0)",timestamp:nil)}
        scrollClient.messages.append(ChatMessage(id:"media",role:"assistant",text:"Delayed previews",timestamp:nil,mediaSources:["image","video"]))
        scrollClient.attachments = [Attachment(id:0,name:"image.png",source:"image"),Attachment(id:1,name:"video.mp4",source:"video")]
        let scrollWindow = NSWindow(contentRect:NSRect(x:0,y:0,width:900,height:650),styleMask:[.titled],backing:.buffered,defer:false)
        scrollWindow.isExcludedFromWindowsMenu = true;scrollWindow.isReleasedWhenClosed = false
        scrollWindow.contentView = NSHostingView(rootView:MainView(client:scrollClient))
        scrollWindow.orderBack(nil)
        func chatObserver(_ view:NSView)->ScrollObserver.ObserverView? {
            if let observer = view as? ScrollObserver.ObserverView {return observer}
            for child in view.subviews {if let observer = chatObserver(child) {return observer}}
            return nil
        }
        var beforePreviewHeight:CGFloat = 0
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
            if let root = scrollWindow.contentView, let scroll = chatObserver(root)?.enclosingScrollView {
                beforePreviewHeight = scroll.documentView?.bounds.height ?? 0
            }
            scrollClient.downloaded[0] = imageURL
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8) {
            if let root = scrollWindow.contentView, let observer = chatObserver(root), let scroll = observer.enclosingScrollView {
                let height = scroll.documentView?.bounds.height ?? 0
                let bottom = scroll.contentView.bounds.maxY
                // Bottom anchor is inside the transcript's 24-point outer padding.
                results["previewGrowthFollowsBottom"] = height > beforePreviewHeight + 40 && abs(height-bottom) <= 25
                observer.reading?()
                scroll.contentView.scroll(to:NSPoint(x:0,y:100));scroll.reflectScrolledClipView(scroll.contentView)
            } else {results["previewGrowthFollowsBottom"] = false}
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.1) {scrollClient.downloaded[1] = videoURL}
        DispatchQueue.main.asyncAfter(deadline:.now()+1.6) {
            if let root = scrollWindow.contentView, let scroll = chatObserver(root)?.enclosingScrollView {
                results["previewGrowthRespectsHistoryReading"] = abs(scroll.contentView.bounds.origin.y-100) < 5
            } else {results["previewGrowthRespectsHistoryReading"] = false}
            scrollClient.composer = "Send while reading history";scrollClient.submit()
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.85) {
            if let root = scrollWindow.contentView, let scroll = chatObserver(root)?.enclosingScrollView {
                results["submitImmediatelyScrollsBottom"] = (scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.maxY <= 28
            } else {results["submitImmediatelyScrollsBottom"] = false}
            scrollWindow.close()
        }
        var calendar = Calendar(identifier:.gregorian);calendar.timeZone = TimeZone(secondsFromGMT:0)!
        let today = calendar.date(from:DateComponents(year:2026,month:11,day:28,hour:0,minute:1))!
        let yesterday = today.addingTimeInterval(-120)
        results["oldMessagesIncludeDate"] = messageTimestamp(yesterday.timeIntervalSince1970*1000,now:today,calendar:calendar) != messageTimestamp(yesterday.timeIntervalSince1970*1000,now:yesterday,calendar:calendar)
        results["sameDayTimeOnly"] = messageTimestamp(today.timeIntervalSince1970*1000,now:today,calendar:calendar) == messageTimestamp(today.timeIntervalSince1970*1000,now:today.addingTimeInterval(60),calendar:calendar)
        results["isoDateFormat"] = messageTimestamp(yesterday.timeIntervalSince1970*1000,now:today,calendar:calendar) == "2026-11-27 23:59"
        let attachmentClient = Client();attachmentClient.selected = "fixture";attachmentClient.composer = "/attach"
        let attachPipe = Pipe();attachmentClient.input = attachPipe.fileHandleForWriting
        var pickerRequested = false
        attachmentClient.submit(attachmentChooser:{pickerRequested = true})
        try? attachPipe.fileHandleForWriting.close()
        results["bareAttachOpensPickerWithoutSending"] = pickerRequested && attachPipe.fileHandleForReading.readDataToEndOfFile().isEmpty && attachmentClient.scrollToLatestRequest == 0
        attachmentClient.input = nil
        attachmentClient.attach("/tmp/a b.png")
        results["attachmentPrefixOnlyOnce"] = attachmentClient.composer == "/attach /tmp/a\\ b.png "
        attachmentClient.composer += "caption"
        attachmentClient.attach("/tmp/c.png")
        results["replaceAttachmentKeepsCaption"] = attachmentClient.composer == "/attach /tmp/c.png caption"
        let emojiEditor = InputTextView();emojiEditor.string = "ab";emojiEditor.setSelectedRange(NSRange(location:1,length:0))
        attachmentClient.composerView = emojiEditor;attachmentClient.showingEmoji = true
        attachmentClient.insertEmoji("🙂")
        let sample = "а щераз будь ласка виконай щось"
        let needed = (sample as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:14)]).width
        results["userBubbleFitsNaturalText"] = userBubbleWidth(sample)-32 >= needed
        results["emojiAtCursor"] = attachmentClient.composer == "a🙂b" && !attachmentClient.showingEmoji
        // Exercise real SwiftUI text wrapping at window widths, not just constants.
        func bubbleHeight(role:String,width:CGFloat)->CGFloat {
            let text = String(repeating:"A long command or response should use the available window width. ",count:24)
            let message = ChatMessage(id:"width-test",role:role,text:role == "tool" ? "bash\n"+text : text,timestamp:nil,autoExpand:true)
            let host = NSHostingView(rootView:MessageBubble(client:attachmentClient,message:message,availableWidth:width).frame(width:width).fixedSize(horizontal:false,vertical:true))
            host.setFrameSize(NSSize(width:width,height:2000))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        for role in ["assistant","tool","user"] {
            let narrow = bubbleHeight(role:role,width:850)
            let wide = bubbleHeight(role:role,width:1850)
            results["responsiveWidth_"+role] = narrow > wide + 30 && wide > 0
        }
        results["shortUserBubbleStaysCompact"] = userBubbleWidth("Hi",availableWidth:1850) == userBubbleWidth("Hi",availableWidth:850)
        results["userBubbleRespectsNarrowViewport"] = userBubbleWidth(String(repeating:"long ",count:300),availableWidth:500) <= 366
        results["verboseExpansionDefaultOff"] = !ToolDisclosure(text:"bash\ncommand").expanded
        results["verboseExpandsBash"] = ToolDisclosure(text:"bash\ncommand",verbose:true).expanded
        results["verboseExpandsOtherTools"] = ToolDisclosure(text:"web_search\nquery",verbose:true).expanded
        let streamClient = Client()
        let streamText = "This answer stays in the same bubble."
        streamClient.apply(["type":"state","selected":"stream","messages":[],"live":" \n ","liveRunId":"run-test"])
        results["emptyStreamHasNoBubble"] = streamClient.displayMessages.isEmpty
        streamClient.apply(["type":"state","selected":"stream","messages":[],"live":streamText,"liveRunId":"run-test"])
        let streamed = streamClient.displayMessages[0]
        streamClient.apply(["type":"state","selected":"stream","messages":[],"live":"","liveRunId":"run-test"])
        results["emptySameRunDeltaKeepsVisibleBubble"] = streamClient.displayMessages == [streamed]
        streamClient.apply(["type":"state","selected":"stream","messages":[],"live":"Replacement","liveRunId":"run-test"])
        results["replacementUsesSameBubbleWithoutBlankFrame"] = streamClient.displayMessages.first?.id == streamed.id && streamClient.displayMessages.first?.text == "Replacement"
        streamClient.apply(["type":"state","selected":"stream","messages":[],"live":streamText,"liveRunId":"run-test"])
        let streamHost = NSHostingView(rootView:MessageBubble(client:streamClient,message:streamed,streaming:true).frame(width:600))
        let streamingHeight = streamHost.fittingSize.height
        streamClient.apply(["type":"state","selected":"stream","messages":[["type":"message","timestamp":Date().timeIntervalSince1970*1000,"data":["role":"assistant","text":streamText,"runId":"run-test"]]],"live":""])
        results["streamFinalSameBubbleID"] = streamClient.displayMessages.count == 1 && streamClient.displayMessages.first?.id == streamed.id && streamClient.displayMessages.first?.streaming == false
        let finalHost = NSHostingView(rootView:MessageBubble(client:streamClient,message:streamClient.displayMessages[0]).frame(width:600))
        results["streamFinalStableLayoutHeight"] = streamingHeight > 0 && abs(finalHost.fittingSize.height-streamingHeight) < 2
        streamClient.apply(["type":"state","selected":"stream","messages":[["type":"message","timestamp":Date().timeIntervalSince1970*1000,"data":["role":"assistant","text":streamText]]],"live":""])
        results["historyKeepsFinalBubbleIdentity"] = streamClient.displayMessages.count == 1 && streamClient.displayMessages[0].id == streamed.id
        streamClient.apply(["type":"state","selected":"stream","messages":[["type":"message","data":["role":"assistant","text":streamText]],["type":"message","data":["role":"assistant","text":streamText]]],"live":""])
        results["identicalMessagesHaveDistinctIdentities"] = Set(streamClient.displayMessages.map(\.id)).count == 2 && streamClient.displayMessages.first?.id == streamed.id
        streamClient.apply(["type":"state","selected":"different","messages":[["type":"message","data":["role":"assistant","text":streamText]]],"live":""])
        results["bubbleIdentityDoesNotCrossSessions"] = streamClient.displayMessages.first?.id != streamed.id
        results["imageDecode"] = NSImage(contentsOf:imageURL) != nil
        results["videoType"] = isAV(videoURL,"video.mp4")
        let testPlayer = AVPlayer(url:videoURL)
        testPlayer.play()

        let prose = "First line\nSecond **line**\n\nLast line"
        let mixed = blocks(prose + "\n# Heading\nAfter")
        results["multilineSelection"] = mixed.count == 3 && {
            guard case .text(let body) = mixed[0], case .heading = mixed[1], case .text("After") = mixed[2] else {return false}
            return body == prose && String(inline(body).characters) == "First line\nSecond line\n\nLast line"
        }()
        results["table"] = blocks(fixture).contains {if case .table(let r) = $0 {return r.count == 3};return false}
        results["code"] = blocks(fixture).contains {if case .code(let s,_) = $0 {return s.contains("native")};return false}
        results["links"] = inline("https://example.com").runs.contains {$0.link != nil}
        results["unsafeSchemeRejected"] = !inline("[x](javascript:alert)").runs.contains {$0.link?.scheme == "javascript"}
        results["literalHTML"] = String(inline("<script>literal</script>").characters).contains("literal")
        DispatchQueue.main.asyncAfter(deadline:.now()+2) {
            results["videoPlayable"] = testPlayer.currentItem?.status == .readyToPlay
            results["videoAdvances"] = testPlayer.currentTime().seconds > 0
            testPlayer.pause()
            let copy = URL(fileURLWithPath:"/tmp/veyterm-native-save-test.png")
            if let bytes = try? Data(contentsOf:imageURL) {try? bytes.write(to:copy,options:.atomic);results["saveBytes"] = (try? Data(contentsOf:copy)) == bytes}
            // Exercise the same event handler as real repeated Up, without sending keys to the user's window.
            let testWindow = NSWindow(contentRect:NSRect(x:0,y:0,width:300,height:300),styleMask:[.titled],backing:.buffered,defer:false)
            testWindow.isExcludedFromWindowsMenu = true;testWindow.isReleasedWhenClosed = false
            let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:300,height:300))
            let document = FlippedTestDocument(frame:NSRect(x:0,y:0,width:300,height:6000))
            scroll.documentView = document;testWindow.contentView = scroll
            let observer = ScrollObserver.ObserverView(frame:NSRect(x:0,y:0,width:1,height:1))
            var followEnabled = true
            observer.reading = {followEnabled = false}
            var positionChanges:[Bool] = []
            observer.bottomChanged = {positionChanges.append($0)}
            document.addSubview(observer)
            observer.viewDidMoveToWindow()
            scroll.contentView.scroll(to:NSPoint(x:0,y:4800))
            let initialY = scroll.contentView.bounds.origin.y
            var previousY = initialY
            var monotonic = true
            for _ in 0..<30 {
                let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:testWindow.windowNumber,context:nil,characters:"\u{F700}",charactersIgnoringModifiers:"\u{F700}",isARepeat:true,keyCode:126)!
                _ = observer.handleInput?(event)
                let y = scroll.contentView.bounds.origin.y
                monotonic = monotonic && y < previousY;previousY = y
            }
            results["repeatedUpMonotonic"] = monotonic && previousY < initialY
            results["upDisablesFollow"] = !followEnabled
            var bottomReached = false
            observer.reachedBottom = {bottomReached = true;followEnabled = true}
            // Layout/programmatic movement alone must not rearm follow.
            scroll.contentView.scroll(to:NSPoint(x:0,y:5700));observer.checkUserBottom()
            results["programmaticBottomDoesNotRearm"] = !bottomReached && !followEnabled
            let endEvent = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:testWindow.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:119)!
            _ = observer.handleInput?(endEvent)
            results["manualBottomRearmsFollow"] = bottomReached && followEnabled
            observer.reportPosition()
            let stableCount = positionChanges.count
            for gap in [0,12,25,5,20,0] {
                scroll.contentView.scroll(to:NSPoint(x:0,y:5700-CGFloat(gap)));observer.reportPosition()
            }
            results["latestBadgeStableAtBottom"] = observer.reportedBottom && positionChanges.count == stableCount
            let keyboardEditor = InputTextView(frame:NSRect(x:0,y:0,width:80,height:30));document.addSubview(keyboardEditor)
            testWindow.makeFirstResponder(keyboardEditor)
            func navEvent(_ code:UInt16)->NSEvent {NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.function,timestamp:0,windowNumber:testWindow.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!}
            let bottomY = scroll.contentView.bounds.origin.y
            _ = observer.handleInput?(navEvent(116))
            results["pageUpFromComposer"] = scroll.contentView.bounds.origin.y < bottomY && !followEnabled
            _ = observer.handleInput?(navEvent(121))
            results["pageDownReturnsLatest"] = abs(scroll.contentView.bounds.origin.y-bottomY) < 2 && followEnabled
            testWindow.makeFirstResponder(nil);observer.keyboardBlocked = {true}
            let heldY = scroll.contentView.bounds.origin.y
            _ = observer.handleInput?(navEvent(126));_ = observer.handleInput?(navEvent(125))
            results["emojiBlocksHistoryArrows"] = scroll.contentView.bounds.origin.y == heldY
            observer.followsBottom = {followEnabled}
            followEnabled = true
            observer.pinBottom()
            var synchronousPin = true
            for height in [6100,6200,6150,6600,6000,6700] {
                document.setFrameSize(NSSize(width:300,height:CGFloat(height)))
                // No run-loop yield: intermediate wrong positions are failures.
                synchronousPin = synchronousPin && abs(scroll.contentView.bounds.maxY-CGFloat(height)) < 1
            }
            results["layoutPinsBottomSynchronously"] = synchronousPin
            followEnabled = false
            scroll.contentView.scroll(to:NSPoint(x:0,y:100))
            for height in [6800,6750,7000] {document.setFrameSize(NSSize(width:300,height:CGFloat(height)))}
            results["layoutPinPreservesReadingPosition"] = abs(scroll.contentView.bounds.origin.y-100) < 1
            observer.removeFromSuperview();testWindow.close()
            results["composerFocusedOnSessionOpen"] = self.window.firstResponder is InputTextView
            let stopPipe = Pipe();self.client.input = stopPipe.fileHandleForWriting
            let stopEvent = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:self.window.windowNumber,context:nil,characters:"\u{F70B}",charactersIgnoringModifiers:"\u{F70B}",isARepeat:false,keyCode:100)!
            let escapeEvent = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:self.window.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:53)!
            self.client.choiceKind = "model";self.client.showingEmoji = true
            let priorFocus = self.client.composerFocusRequest
            results["escapeConsumed"] = self.handleStopKey(escapeEvent) == nil
            results["escapeClosesAndFocusesChat"] = self.client.choiceKind == nil && !self.client.showingEmoji && self.client.composerFocusRequest > priorFocus
            results["f8Consumed"] = self.handleStopKey(stopEvent) == nil
            try? stopPipe.fileHandleForWriting.close()
            let stopData = stopPipe.fileHandleForReading.readDataToEndOfFile()
            results["f8SendsCancel"] = String(data:stopData,encoding:.utf8)?.contains("cancel") == true
            results["escapeNeverSendsCancel"] = String(data:stopData,encoding:.utf8)?.components(separatedBy:"cancel").count == 2
            self.client.input = nil
            let mediaClient = Client()
            let mediaPipe = Pipe();mediaClient.input = mediaPipe.fileHandleForWriting
            var mediaState:Object = ["type":"state","selected":"media-test","media":[["id":0,"name":"old.png","source":"/old.png"],["id":1,"name":"fresh.mp4","source":"/fresh.mp4"]]]
            mediaClient.apply(mediaState)
            results["historyMediaManual"] = mediaClient.loading.isEmpty
            mediaState["newMedia"] = ["/fresh.mp4"]
            mediaClient.apply(mediaState);mediaClient.apply(mediaState)
            results["newMediaAutoLoads"] = mediaClient.loading == Set([1])
            try? mediaPipe.fileHandleForWriting.close()
            let sent = String(data:mediaPipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8) ?? ""
            results["autoPreviewOnce"] = sent.split(separator:"\n").count == 1 && sent.contains("preview")
            let passivePlayer = AVPlayer(url:videoURL)
            results["videoNotAutoplayed"] = passivePlayer.rate == 0
            for (code,kind) in [(UInt16(120),"model"),(UInt16(99),"thinking")] {
                let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:self.window.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:code)!
                _ = self.handleStopKey(event)
                results["hotkey-"+kind] = self.client.choiceKind == kind
                self.client.choiceKind = nil
            }
            let reasoningPipe = Pipe();self.client.input = reasoningPipe.fileHandleForWriting
            let reasoningEvent = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:self.window.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:118)!
            _ = self.handleStopKey(reasoningEvent)
            try? reasoningPipe.fileHandleForWriting.close()
            results["f4CyclesReasoning"] = String(data:reasoningPipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8)?.contains("cycleReasoning") == true
            self.client.input = nil
            func findSplit(_ view:NSView)->NSSplitView? {
                if let split = view as? NSSplitView, !split.isVertical, split.arrangedSubviews.count == 2 {return split}
                for child in view.subviews {if let split = findSplit(child) {return split}}
                return nil
            }
            let editorHeight = self.client.composerView?.enclosingScrollView?.frame.height ?? 0
            results["initialEditorThreeFourLines"] = editorHeight >= 70 && editorHeight <= 100
            if let root = self.window.contentView, let split = findSplit(root) {
                let original = split.arrangedSubviews[0].frame.height
                let lowerBefore = split.arrangedSubviews[1].frame.height
                split.setPosition(original-40,ofDividerAt:0);split.layoutSubtreeIfNeeded()
                results["nativeVerticalResize"] = abs(split.arrangedSubviews[1].frame.height-lowerBefore) > 20
                split.setPosition(original,ofDividerAt:0)
            } else {results["nativeVerticalResize"] = false}
            results["verboseNotInWindowTitle"] = !self.window.title.contains("noverb") && !self.window.title.contains(" · verb")
            results["window"] = self.window.isVisible
            results["messageRoles"] = self.client.messages.map(\.role) == ["user","assistant"]
            results["mediaOwnedByMessage"] = self.client.messages.last?.mediaSources == ["fixture:image","fixture:video"] && self.client.messages.first?.mediaSources.isEmpty == true
            let rows = [SessionRow(id:"a",name:"First",model:"x"),SessionRow(id:"b",name:"Second",model:"y")]
            var chosen:String?
            let picker = SessionPicker(rows:rows,selection:Binding(get:{chosen},set:{chosen = $0}),onOpen:{_ in})
            let coordinator = SessionPicker.Coordinator(picker);coordinator.rows = rows
            let table = SessionTable();table.addTableColumn(NSTableColumn(identifier:NSUserInterfaceItemIdentifier("session")))
            table.dataSource = coordinator;table.delegate = coordinator;table.reloadData()
            var selectionPass = true
            for i in 0..<20 {
                let index = i % 2
                table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false)
                selectionPass = selectionPass && chosen == rows[index].id
            }
            results["repeatedNativeSelection"] = selectionPass
            table.deselectAll(nil)
            _ = table.becomeFirstResponder()
            results["tableFocusSelectsFirst"] = table.selectedRow == 0 && chosen == "a"
            table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
            _ = table.becomeFirstResponder()
            results["tableFocusPreservesSelection"] = table.selectedRow == 1 && chosen == "b"


            results["chatScreen"] = !self.client.showingPicker
            func scrollToTop(_ view:NSView) {
                if let scroll = view as? NSScrollView, (scroll.documentView?.bounds.height ?? 0) > 1000 {
                    scroll.contentView.scroll(to:.zero);scroll.reflectScrolledClipView(scroll.contentView)
                }
                for child in view.subviews {scrollToTop(child)}
            }
            if let root = self.window.contentView {scrollToTop(root)}
            if let view = self.window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                view.cacheDisplay(in:view.bounds,to:bitmap)
                if let data = bitmap.representation(using:.png,properties:[:]) {try? data.write(to:URL(fileURLWithPath:"/tmp/veyterm-native-ui.png"))}
            }
            self.client.showingPicker = true
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                let editor = self.window.firstResponder as? NSTextView
                results["pickerFindFocused"] = editor?.isFieldEditor == true && !(editor is InputTextView)
                let tabEvent = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:self.window.windowNumber,context:nil,characters:"\t",charactersIgnoringModifiers:"\t",isARepeat:false,keyCode:48)!
                editor?.keyDown(with:tabEvent)
                let focusedTable = self.window.firstResponder as? SessionTable
                results["tabEntersFirstConversation"] = focusedTable?.selectedRow == 0
                self.client.showingPicker = false
                self.client.model = "beta"
                self.client.modelOptions = ["default","provider/alpha","provider/beta"]
                self.client.openChoice("model")
                DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
                    let sheet = self.window.attachedSheet
                    func findTable(_ view:NSView)->SessionTable? {
                        if let table = view as? SessionTable {return table}
                        for child in view.subviews {if let table = findTable(child) {return table}}
                        return nil
                    }
                    let initialTable = sheet?.contentView.flatMap {findTable($0)}
                    results["modelCurrentSelected"] = initialTable?.selectedRow == 2
                    let fieldEditor = sheet?.firstResponder as? NSTextView
                    results["modelPlaceholder"] = (fieldEditor?.delegate as? PickerSearchField)?.placeholderString == "Find a model"
                    results["modelModalFilterFocused"] = fieldEditor?.isFieldEditor == true
                    fieldEditor?.insertText("beta",replacementRange:NSRange(location:NSNotFound,length:0))
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
                        func tableIn(_ view:NSView)->SessionTable? {
                            if let t = view as? SessionTable {return t}
                            for child in view.subviews {if let t = tableIn(child) {return t}}
                            return nil
                        }
                        let table = sheet?.contentView.flatMap {tableIn($0)}
                        results["modelModalTypedFilter"] = table?.numberOfRows == 1
                        let choicePipe = Pipe();self.client.input = choicePipe.fileHandleForWriting
                        table?.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
                        table?.openSelected?()
                        try? choicePipe.fileHandleForWriting.close()
                        let choice = String(data:choicePipe.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8) ?? ""
                        let choiceObject = choice.data(using:.utf8).flatMap {try? JSONSerialization.jsonObject(with:$0)} as? Object
                        results["modelModalChoosesFiltered"] = choiceObject?["text"] as? String == "/model provider/beta" && self.client.choiceKind == nil
                        self.client.input = nil
                        let data = try! JSONSerialization.data(withJSONObject:results,options:.prettyPrinted)
                        try? data.write(to:URL(fileURLWithPath:"/tmp/veyterm-native-ui-test.json"))
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
                            self.client.thinking = "high"
                            self.client.thinkingOptions = ["default","low","high"]
                            self.client.openChoice("thinking")
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
                                let thinkingSheet = self.window.attachedSheet
                                let thinkingTable = thinkingSheet?.firstResponder as? SessionTable
                                results["thinkingListFocusedAndSelected"] = thinkingTable?.selectedRow == 2
                                func hasSearch(_ view:NSView)->Bool {
                                    view is PickerSearchField || view.subviews.contains(where:hasSearch)
                                }
                                results["thinkingHasNoFilter"] = thinkingSheet?.contentView.map { !hasSearch($0) } == true
                                let data = try! JSONSerialization.data(withJSONObject:results,options:.prettyPrinted)
                                try? data.write(to:URL(fileURLWithPath:"/tmp/veyterm-native-ui-test.json"))
                                self.client.choiceKind = nil
                                NSApp.activate(ignoringOtherApps:true)
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
                                    if let sheet = self.window.attachedSheet {self.window.endSheet(sheet)}
                                    results.merge(self.testMultipleWindows()) {_,new in new}
                                    self.client.composer = "";self.window.makeKeyAndOrderFront(nil)
                                    self.client.emojiCategory = 0;self.client.emojiSelection = 0
                                    self.client.showingEmoji = true
                                    func postEmojiKey(_ code:UInt16,_ characters:String) {
                                        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:self.window.windowNumber,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code)!
                                        NSApp.postEvent(event,atStart:false)
                                    }
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.35) {postEmojiKey(124,"\u{F703}")}
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.50) {postEmojiKey(125,"\u{F701}")}
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.65) {postEmojiKey(36,"\r")}
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.85) {
                                        results["realPopoverParentWindowArrowKeys"] = self.client.composer == "😍" && !self.client.showingEmoji
                                        self.client.showingEmoji = false
                                        let data = try! JSONSerialization.data(withJSONObject:results,options:.prettyPrinted)
                                        try? data.write(to:URL(fileURLWithPath:"/tmp/veyterm-native-ui-test.json"))
                                        NSApp.terminate(nil)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {!returningToLogin}
    func applicationWillTerminate(_ notification:Notification) {if let stopMonitor {NSEvent.removeMonitor(stopMonitor)};for model in Array(clients.values) {model.close()};launchEnvironment.removeAll()}
}
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.run()
