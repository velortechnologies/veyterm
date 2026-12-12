import PhotosUI
import QuickLook
import SwiftUI

let mint = Color(red: 0.44, green: 0.93, blue: 0.79)
let ink = Color(red: 0.037, green: 0.047, blue: 0.063)
let panel = Color(red: 0.088, green: 0.102, blue: 0.13)
@main struct Veyterm: App {
  @StateObject private var client = Client()
  @Environment(\.scenePhase) var phase
  var body: some Scene {
    WindowGroup {
      Group {
        if client.active { Sessions() } else { Entry() }
      }
      .environmentObject(client)
      #if targetEnvironment(simulator)
        .task {
          let env = ProcessInfo.processInfo.environment
          if let port = env["VT_TEST_PORT"], let pin = env["VT_TEST_PIN"], !client.saved {
            client.connect(Login(host: "wss://127.0.0.1:" + port, token: "fixture", pin: pin))
            for _ in 0..<90 {
              try? await Task.sleep(for: .milliseconds(120))
              if client.state.rows("sessions").count > 0 {
                client.select("veyterm-fault-test")
                break
              }
            }
            for _ in 0..<50 {
              try? await Task.sleep(for: .milliseconds(120))
              if !client.state.rows("messages").isEmpty {
                client.draft = "Check the link"
                client.submit()
                break
              }
            }
          }
        }
      #endif
      .tint(mint).preferredColorScheme(.dark)
      .overlay {
        if phase != .active {
          ink.ignoresSafeArea().overlay(
            Image(
              uiImage: UIImage(
                contentsOfFile: Bundle.main.path(forResource: "Mark", ofType: "png") ?? "")
                ?? UIImage(systemName: "terminal")!
            ).resizable().frame(width: 96, height: 96))
        }
      }
      .onChange(of: phase, initial: true) { _, p in
        if p == .background { client.lock(background: true) }
        if p == .active { client.foreground() }
      }
    }
  }
}

struct Entry: View {
  @EnvironmentObject var c: Client
  @State private var host = ""
  @State private var token = ""
  @State private var pin = ""
  @State private var reset = false
  @State private var biometric = true
  var ready: Bool {
    !token.isEmpty && !host.isEmpty
      && (pin.isEmpty || (pin.count == 64 && pin.allSatisfy { $0.isHexDigit }))
  }
  var body: some View {
    ScrollView {
      VStack(spacing: 24) {
        Image(
          uiImage: UIImage(
            contentsOfFile: Bundle.main.path(forResource: "Mark", ofType: "png") ?? "") ?? UIImage(
              systemName: "terminal")!
        ).resizable().frame(width: 96, height: 96).clipShape(.rect(cornerRadius: 23))
        VStack(spacing: 7) {
          Text("Veyterm").font(.system(size: 36, weight: .semibold, design: .rounded))
          Text("OPENCLAW  /  TERMINAL").font(.caption.monospaced().bold()).tracking(2)
            .foregroundStyle(mint)
        }
        if !c.saved {
          VStack(alignment: .leading, spacing: 12) {
            field("Gateway", "network", "host:18789", $host)
            field("Access token", "key", "Gateway token", $token, secret: true)
            field("Certificate SHA-256", "checkmark.shield", "Optional TLS fingerprint", $pin)
            Toggle("Keep in Keychain with Face ID", isOn: $biometric).font(.subheadline)
          }
          .textInputAutocapitalization(.never).autocorrectionDisabled().tint(mint)
        }
        if !c.issue.isEmpty { Text(c.issue).foregroundStyle(.orange).font(.footnote) }
        Button {
          if c.saved {
            Task { await c.authenticate() }
            return
          }
          let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
          guard let url = URL(string: address.contains("://") ? address : "wss://" + address),
            url.scheme == "wss", url.host != nil, url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil
          else {
            c.issue = "Enter a valid WSS address without credentials."
            return
          }
          let data = Login(host: url.absoluteString, token: token, pin: pin.lowercased())
          if biometric { Task { await c.authenticate(data) } } else { c.connect(data) }
        } label: {
          Label(
            c.saved ? "Unlock Veyterm" : "Connect",
            systemImage: c.saved || biometric ? "faceid" : "arrow.right"
          )
          .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
        }.buttonStyle(.borderedProminent).foregroundStyle(ink).disabled(
          c.busy || (!c.saved && !ready))
        if c.saved {
          Button("Forget connection", role: .destructive) { reset = true }
            .confirmationDialog(
              "Remove the saved token from this iPhone?", isPresented: $reset,
              titleVisibility: .visible
            ) {
              Button("Forget connection", role: .destructive) { c.forget() }
            }
        } else {
          Text(
            biometric
              ? "First connection? Approve this device on the Gateway. Your token stays on this iPhone."
              : "Session only. Going to the background disconnects you."
          )
          .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
      }.padding(.horizontal, 26).padding(.top, c.saved ? 148 : 52).padding(.bottom)
    }.background(ink).scrollDismissesKeyboard(.interactively)
  }
  func field(
    _ label: String, _ icon: String, _ prompt: String, _ value: Binding<String>,
    secret: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(label).font(.subheadline.weight(.medium))
      HStack(spacing: 12) {
        Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
        if secret {
          SecureField(prompt, text: value)
        } else {
          TextField(prompt, text: value).keyboardType(.URL)
        }
      }.font(.callout.monospaced()).padding(15).background(panel, in: .rect(cornerRadius: 14))
    }
  }
}

struct Sessions: View {
  @EnvironmentObject var c: Client
  @State var query = ""
  var rows: [Obj] {
    c.state.rows("sessions").filter {
      query.isEmpty
        || ($0.str("name") + " " + $0.str("key") + " " + $0.str("model"))
          .localizedCaseInsensitiveContains(query)
    }
  }
  var body: some View {
    NavigationStack {
      List {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            c.state.str("connection").isEmpty ? "Connecting…" : c.state.str("connection"),
            systemImage: "network"
          )
          .font(.caption.monospaced()).foregroundStyle(c.online ? mint : .orange)
          if !c.state.str("notice").isEmpty {
            Text(c.state.str("notice")).font(.footnote).textSelection(.enabled)
          }
        }.listRowBackground(Color.clear)
        ForEach(rows, id: \.selfKey) { row in
          Button {
            c.select(row.str("key"))
          } label: {
            HStack(spacing: 14) {
              Image(systemName: "terminal").foregroundStyle(mint).frame(width: 36, height: 36)
                .background(mint.opacity(0.09), in: .circle)
              VStack(alignment: .leading, spacing: 4) {
                Text(row.str("name")).foregroundStyle(.white).font(.headline).lineLimit(2)
                Text(row.str("model")).font(.caption.monospaced()).foregroundStyle(.secondary)
                  .lineLimit(1)
              }
              Spacer()
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 5)
          }.listRowBackground(panel)
        }
      }
      .scrollContentBackground(.hidden).background(ink)
      .navigationTitle("Sessions")
      .searchable(text: $query, prompt: "Find a conversation")
      .refreshable { c.send("refresh") }
      .toolbar {
        ToolbarItem(placement: .topBarLeading) { Button("Lock", systemImage: "lock") { c.lock() } }
        ToolbarItem(placement: .topBarTrailing) {
          Button("New session", systemImage: "square.and.pencil") { c.select(nil) }.disabled(
            !c.online)
        }
      }
      .navigationDestination(isPresented: $c.inChat) { Chat() }
    }
  }
}
extension Dictionary where Key == String, Value == Any { var selfKey: String { str("key") } }

struct Chat: View {
  @EnvironmentObject var c: Client
  @State private var voice = false
  @State var importing = false
  @State var pickPhoto = false
  @State var photo: PhotosPickerItem?
  @State var models = false
  @State var follow = true
  @State private var scrolling = false
  @FocusState private var composing: Bool
  var verbose: Bool { c.state["verbose"] as? Bool == true }
  func showModels() {
    composing = false
    c.send("models")
    models = true
  }

  var rows: [Obj] { c.state.rows("messages") }
  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 16) {
          ForEach(rows.indices, id: \.self) { i in
            MessageView(row: rows[i])
          }
          if !c.state.str("live").isEmpty {
            Response(text: c.state.str("live"))
          }
          Color.clear.frame(height: 1).id("end")
        }.padding(16)
      }
      .scrollDismissesKeyboard(.interactively)
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .defaultScrollAnchor(follow ? .bottom : nil, for: .sizeChanges)
      .onScrollPhaseChange { _, phase, context in
        if phase == .interacting {
          scrolling = true
          follow = false
        }
        if phase == .idle && scrolling {
          scrolling = false
          let g = context.geometry
          follow = g.contentSize.height - g.visibleRect.maxY < 35
        }
      }
      .onScrollGeometryChange(for: CGFloat.self) { g in
        g.contentSize.height - g.visibleRect.height
      } action: { _, _ in
        if follow && !scrolling && !models { proxy.scrollTo("end", anchor: .bottom) }
      }
      .onChange(of: models) { _, open in
        if !open && follow { proxy.scrollTo("end", anchor: .bottom) }
      }
      .simultaneousGesture(TapGesture().onEnded { composing = false })
      .overlay(alignment: .bottomTrailing) {
        if !follow {
          Button("Latest", systemImage: "arrow.down") {
            proxy.scrollTo("end", anchor: .bottom)
            follow = true
          }.buttonStyle(.borderedProminent).foregroundStyle(ink).padding()
        }
      }
    }
    .background(ink).navigationTitle(c.title).navigationBarTitleDisplayMode(.inline)
    .safeAreaInset(edge: .bottom, spacing: 0) { composer }
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("Change model", systemImage: "cpu", action: showModels)
          Menu("Thinking · " + c.state.str("thinking")) {
            ForEach(c.state["thinkingOptions"] as? [String] ?? [], id: \.self) { opt in
              Button(opt) { c.send("send", "/think " + opt) }
            }
          }
          Button("Reasoning · " + c.state.str("reasoning")) { c.send("cycleReasoning") }
          Button(verbose ? "Verbose: On" : "Verbose: Off") {
            c.toggleVerbose()
          }
          Button("Lock", systemImage: "lock") { c.lock() }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
      }
    }
    .sheet(isPresented: $voice) { VoiceSheet(session: c.selected).id(c.selected) }
    .onDisappear { c.audio.stop() }
    .sheet(isPresented: $models) { ModelPicker() }
    .fullScreenCover(item: $c.gallery) { selection in
      SessionGallery(source: selection.id)
    }
    .quickLookPreview($c.preview)
    .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
      do {
        let url = try result.get()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try c.stage(url)
      } catch { c.issue = error.localizedDescription }
    }
    .photosPicker(isPresented: $pickPhoto, selection: $photo, matching: .images)
    .onChange(of: photo) { _, item in
      guard let item else { return }
      Task {
        defer { photo = nil }
        do {
          guard let bytes = try await item.loadTransferable(type: Data.self),
            let jpeg = UIImage(data: bytes)?.jpegData(compressionQuality: 0.85)
          else { return }
          let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString + ".jpg")
          try jpeg.write(to: url, options: .completeFileProtection)
          c.attachment = url
        } catch { c.issue = error.localizedDescription }
      }
    }
  }
  var composer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !c.issue.isEmpty || !c.state.str("notice").isEmpty {
        Text(c.issue.isEmpty ? c.state.str("notice") : c.issue).font(.caption).foregroundStyle(
          .secondary
        ).lineLimit(3)
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack {
          Circle().fill(c.online ? mint : .orange).frame(width: 7, height: 7)
          Button(c.state.str("model").isEmpty ? "Model" : c.state.str("model"), action: showModels)
            .accessibilityIdentifier("models")
          Button {
            c.toggleVerbose()
          } label: {
            Text("Verbose").foregroundStyle(verbose ? ink : mint)
              .padding(.horizontal, 7).padding(.vertical, 5)
              .background(verbose ? mint : panel, in: Capsule())
          }.accessibilityValue(verbose ? "On" : "Off")
          Text(
            [c.state.str("thinking"), c.state.str("context"), c.state.str("quota")].filter {
              !$0.isEmpty
            }.joined(separator: " · ")
          ).foregroundStyle(.secondary)
        }.font(.caption.monospaced())
      }
      if let url = c.attachment {
        Button {
          c.attachment = nil
        } label: {
          Label(url.lastPathComponent, systemImage: "xmark.circle")
        }.lineLimit(1)
      }
      if c.draft.hasPrefix("/") && !c.draft.contains(" ") {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack {
            ForEach(
              ["/model", "/think", "/reasoning", "/status", "/help", "/compact", "/new"].filter {
                $0.hasPrefix(c.draft)
              }, id: \.self
            ) { cmd in Button(cmd) { c.draft = cmd + " " }.buttonStyle(.bordered) }
          }
        }
      }
      HStack(alignment: .bottom, spacing: 12) {
        Menu {
          Button("Files", systemImage: "paperclip") { importing = true }
          Button("Photo", systemImage: "photo") { pickPhoto = true }
        } label: {
          Image(systemName: "plus.circle").font(.title2).frame(height: 40)
        }
        TextField("Message", text: $c.draft, axis: .vertical).lineLimit(1...7)
          .focused($composing).accessibilityIdentifier("composer")
          .padding(10).background(panel, in: .rect(cornerRadius: 18))
        if composing {
          Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") {
            composing = false
          }
          .labelStyle(.iconOnly).frame(width: 40, height: 40)
        }
        if c.attachment == nil && !composing {
          Button("Record voice", systemImage: "mic.fill") { voice = true }
            .labelStyle(.iconOnly).font(.title2).frame(width: 36, height: 40)
        }
        if c.state["working"] as? Bool == true {
          Button("Stop", systemImage: "stop.circle.fill") { c.send("cancel") }.labelStyle(.iconOnly)
            .foregroundStyle(.orange).font(.title).frame(height: 40)
        }
        Button {
          follow = true
          c.submit()
        } label: {
          Image(systemName: "arrow.up.circle.fill").font(.largeTitle).frame(height: 40)
        }.accessibilityLabel("Send")
          .disabled(!c.online || (c.draft.isEmpty && c.attachment == nil))
      }
    }.padding(.horizontal).padding(.vertical, 10).background(.ultraThinMaterial)
  }
}
extension Dictionary where Key == String, Value == Any {
  var mediaID: Int { self["id"] as? Int ?? -1 }
}
struct ModelPicker: View {
  @EnvironmentObject var c: Client
  @Environment(\.dismiss) var dismiss
  @State var q = ""
  var body: some View {
    NavigationStack {
      List(
        (c.state["modelOptions"] as? [String] ?? []).filter {
          q.isEmpty || $0.localizedCaseInsensitiveContains(q)
        }, id: \.self
      ) { choice in
        Button(choice) {
          c.send("send", "/model " + choice)
          dismiss()
        }
      }.searchable(text: $q).navigationTitle("Model")
        .toolbar { Button("Done") { dismiss() } }
    }
  }
}
