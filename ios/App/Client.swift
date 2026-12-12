import LocalAuthentication
import Security
import SwiftUI

typealias Obj = [String: Any]
extension Dictionary where Key == String, Value == Any {
  func str(_ key: String) -> String { self[key] as? String ?? "" }
  func rows(_ key: String) -> [Obj] { self[key] as? [Obj] ?? [] }
}
struct Login: Codable {
  let host: String
  let token: String
  let pin: String
}
enum Vault {
  static let query: Obj = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.veyterm") + ".gateway",
    kSecAttrAccount as String: "primary",
  ]
  static func store(_ login: Login) throws {
    guard
      let acl = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
    else { throw failure(errSecAuthFailed) }
    var q = query
    q[kSecAttrAccessControl as String] = acl
    q[kSecValueData as String] = try JSONEncoder().encode(login)
    let rc = SecItemAdd(q as CFDictionary, nil)
    if rc != errSecSuccess { throw failure(rc) }
  }
  static func read(_ context: LAContext) throws -> Login {
    var q = query
    q[kSecUseAuthenticationContext as String] = context
    q[kSecReturnData as String] = true
    var item: CFTypeRef?
    let rc = SecItemCopyMatching(q as CFDictionary, &item)
    guard rc == errSecSuccess, let bytes = item as? Data else { throw failure(rc) }
    return try JSONDecoder().decode(Login.self, from: bytes)
  }
  static func forget() throws {
    let rc = SecItemDelete(query as CFDictionary)
    if rc != errSecSuccess && rc != errSecItemNotFound { throw failure(rc) }
  }
  static func failure(_ rc: OSStatus) -> NSError {
    NSError(domain: NSOSStatusErrorDomain, code: Int(rc))
  }
}

@MainActor final class Client: ObservableObject {
  let audio = AudioPlayback()
  init() {
    // The Rust sender reads asynchronously. Reclaim its temp files on next launch.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VeytermVoice")
    try? FileManager.default.removeItem(at: folder)
  }
  @Published var state: Obj = [:]
  @Published var active = false
  @Published var issue = ""
  @Published var saved = UserDefaults.standard.bool(forKey: "saved")
  @Published var busy = false
  @Published var gallery: GallerySelection?
  @Published private(set) var mediaErrors: [String: String] = [:]
  @Published var preview: URL?
  @Published var inChat = false
  @Published var draft = ""
  @Published var attachment: URL?
  @Published var downloaded: [String: URL] = [:]
  private var loading = Set<String>()
  private var attempted = Set<String>()
  private var requestedPreview: String?
  private var autoUnlock = true
  func foreground() {
    guard autoUnlock, saved, !active, !busy else { return }
    autoUnlock = false
    Task { await authenticate() }
  }
  private func clearMedia() {
    audio.stop()
    gallery = nil
    mediaErrors.removeAll()
    downloaded.removeAll()
    loading.removeAll()
    attempted.removeAll()
    requestedPreview = nil
    preview = nil
  }
  func open(_ file: Obj) {
    audio.stop()
    requestedPreview = nil
    if file.isGalleryMedia {
      gallery = GallerySelection(id: file.source)
    } else if let url = downloaded[file.source] {
      preview = url
    } else {
      requestedPreview = file.source
      load(file, automatic: false)
    }
  }
  func load(_ file: Obj, automatic: Bool) {
    let source = file.source
    guard downloaded[source] == nil, !loading.contains(source) else { return }
    if automatic && attempted.contains(source) { return }
    attempted.insert(source)
    loading.insert(source)
    mediaErrors[source] = nil
    send(automatic ? "inline" : "preview", source, id: file.mediaID)
  }
  private var handle: UnsafeMutableRawPointer?
  private var unlock: LAContext?
  private var timer: Task<Void, Never>?
  private var returnKey = ""
  private var waitingForSelection = false
  var online: Bool { state.str("connection").hasPrefix("CONNECTED ") }
  var selected: String { state.str("selected") }
  var title: String {
    state.rows("sessions").first { $0.str("key") == selected }?.str("name") ?? "Veyterm"
  }
  func authenticate(_ newLogin: Login? = nil) async {
    guard !busy, !active else { return }
    issue = ""
    busy = true
    let context = LAContext()
    unlock = context
    defer {
      if unlock === context {
        busy = false
        unlock = nil
      }
      context.invalidate()
    }
    do {
      try await context.evaluatePolicy(
        .deviceOwnerAuthenticationWithBiometrics, localizedReason: "Unlock Veyterm")
      guard unlock === context else { return }
      if let login = newLogin {
        try Vault.store(login)
        UserDefaults.standard.set(true, forKey: "saved")
        saved = true
        connect(login)
      } else {
        let login = try await Task.detached { try Vault.read(context) }.value
        guard unlock === context else { return }
        connect(login)
      }
    } catch { if unlock === context { issue = error.localizedDescription } }
  }
  func forget() {
    do {
      try Vault.forget()
      lock()
      returnKey = ""
      draft = ""
      attachment = nil
      UserDefaults.standard.set(false, forKey: "saved")
      saved = false
      issue = ""
    } catch { issue = error.localizedDescription }
  }
  func lock(background: Bool = false) {
    autoUnlock = background && (active || autoUnlock)
    clearMedia()
    unlock?.invalidate()
    unlock = nil
    busy = false
    if inChat { returnKey = selected }
    timer?.cancel()
    timer = nil
    if let handle { vt_stop(handle) }
    handle = nil
    active = false
    state = [:]
    inChat = false
    waitingForSelection = false
    preview = nil
    issue = ""
    if !saved {
      returnKey = ""
      draft = ""
      attachment = nil
    }
  }
  private var verboseEnabled = UserDefaults.standard.bool(forKey: "verboseEnabled")
  func toggleVerbose() {
    verboseEnabled.toggle()
    UserDefaults.standard.set(verboseEnabled, forKey: "verboseEnabled")
    send("toggleVerbose")
  }
  func connect(_ login: Login) {
    handle = vt_start(login.host, login.token, login.pin)
    // Each new Rust handle starts with verbose off. Restore before selecting any chat.
    if verboseEnabled { send("toggleVerbose") }
    active = true
    timer = Task { [weak self] in
      while !Task.isCancelled {
        self?.poll()
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }
  func send(_ action: String, _ text: String = "", id: Int? = nil) {
    guard let handle else { return }
    var obj: Obj = ["action": action, "text": text]
    if let id { obj["id"] = id }
    guard let data = try? JSONSerialization.data(withJSONObject: obj),
      let line = String(data: data, encoding: .utf8)
    else { return }
    vt_send(handle, line)
  }
  func select(_ key: String?) {
    draft = ""
    attachment = nil
    issue = ""
    waitingForSelection = true
    send(key == nil ? "new" : "select", key ?? "")
    if key == selected {
      inChat = true
      waitingForSelection = false
    }
  }
  func submit() {
    guard online, !selected.isEmpty else { return }
    var message = draft
    if let attachment {
      let path = attachment.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
        of: " ", with: "\\ ")
      message = "/attach " + path + " " + draft
    } else if draft.hasPrefix("/attach") || draft.hasPrefix("/save") {
      issue = "Use the + button to share a file."
      return
    }
    guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    issue = ""
    send("send", message)
    draft = ""
    attachment = nil
  }
  func stage(_ url: URL) throws {
    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size <= 16 * 1024 * 1024
    else { throw CocoaError(.fileReadTooLarge) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dest = dir.appendingPathComponent(url.lastPathComponent)
    try FileManager.default.copyItem(at: url, to: dest)
    attachment = dest
  }
  private func poll() {
    guard let handle else { return }
    while let ptr = vt_next(handle) {
      defer { vt_release(ptr) }
      guard
        let obj = try? JSONSerialization.jsonObject(with: Data(String(cString: ptr).utf8)) as? Obj
      else { continue }
      switch obj.str("type") {
      case "state":
        let old = selected
        if old != obj.str("selected") { clearMedia() }
        state = obj
        if !returnKey.isEmpty
          && obj.rows("sessions").contains(where: { $0.str("key") == returnKey })
        {
          let key = returnKey
          returnKey = ""
          waitingForSelection = true
          send("select", key)
        }
        if !selected.isEmpty && (waitingForSelection && selected != old) {
          inChat = true
          waitingForSelection = false
        }
        if selected.isEmpty && !waitingForSelection { inChat = false }
        if !obj.str("input").isEmpty && draft.isEmpty && !obj.str("input").hasPrefix("/attach") {
          draft = obj.str("input")
          send("clearInput")
        }
      case "media", "mediaError":
        guard selected == obj.str("session") else { continue }
        let source = obj.str("source")
        loading.remove(source)
        let show = requestedPreview == source
        if show { requestedPreview = nil }
        if obj.str("type") == "media" {
          let url = URL(fileURLWithPath: obj.str("path"))
          downloaded[source] = url
          if show { preview = url }
        } else {
          mediaErrors[source] = obj.str("error")
          if show { issue = obj.str("error") }
        }
      default: issue = "Connection ended. Lock and reopen Veyterm."
      }
    }
  }
}
