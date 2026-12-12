import AVFoundation
import SwiftUI

extension URL {
  var isSound: Bool { ["mp3", "m4a", "wav", "aac", "aiff", "caf", "flac"].contains(pathExtension.lowercased()) }
}

private func clockText(_ value: TimeInterval) -> String {
  String(format: "%d:%02d", Int(value) / 60, Int(value) % 60)
}

@MainActor final class AudioPlayback: ObservableObject {
  @Published var url: URL?
  @Published var playing = false
  @Published var position = 0.0
  private var player: AVAudioPlayer?
  private var ticker: Task<Void, Never>?
  var duration: Double { player?.duration ?? 0 }

  func stop() {
    ticker?.cancel()
    player?.stop()
    if player != nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    player = nil
    playing = false
    position = 0
    url = nil
  }
  func seek(_ time: Double) {
    player?.currentTime = time
    position = time
  }
  func toggle(_ file: URL) throws {
    if url != file {
      stop()
      player = try AVAudioPlayer(contentsOf: file)
      url = file
    }
    guard let player else { return }
    ticker?.cancel()
    let session = AVAudioSession.sharedInstance()
    if player.isPlaying {
      player.pause()
      playing = false
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      return
    }
    try session.setCategory(.playback, mode: .spokenAudio)
    try session.setActive(true)
    guard player.play() else { stop(); throw CocoaError(.fileReadCorruptFile) }
    playing = true
    ticker = Task { [weak self] in
      while !Task.isCancelled {
        if !player.isPlaying { self?.stop(); return }
        self?.position = player.currentTime
        try? await Task.sleep(for: .milliseconds(150))
      }
    }
  }
}

struct SoundBar: View {
  let url: URL
  @ObservedObject var audio: AudioPlayback
  @State private var error = ""
  var body: some View {
    let current = audio.url == url
    let active = current && audio.playing
    VStack(alignment: .leading) {
      HStack {
        Button {
          do { try audio.toggle(url); error = "" }
          catch { self.error = error.localizedDescription }
        } label: {
          Image(systemName: active ? "pause.circle.fill" : "play.circle.fill").font(.title)
        }.accessibilityLabel(active ? "Pause audio" : "Play audio")
        if current {
          Slider(value: Binding(get: { audio.position }, set: { audio.seek($0) }),
                 in: 0...max(0.01, audio.duration))
          Text(clockText(audio.position) + " / " + clockText(audio.duration)).monospacedDigit()
        } else {
          Label("Audio", systemImage: "waveform")
          Spacer()
        }
        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
      }
      if !error.isEmpty { Text(error).foregroundStyle(.orange) }
    }.font(.caption).padding(10).background(panel, in: .rect(cornerRadius: 16))
  }
}

struct VoiceSheet: View {
  @EnvironmentObject private var client: Client
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var recorder: AVAudioRecorder?
  @State private var recording = false
  @State private var ready = false
  @State private var error = ""
  @State private var elapsed = 0.0
  @State private var sent = false
  @State private var file = FileManager.default.temporaryDirectory
    .appendingPathComponent("VeytermVoice", isDirectory: true)
    .appendingPathComponent("Voice-\(UUID().uuidString).m4a")
  let session: String
  private let settings: [String: Any] = [
    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000
  ]

  var body: some View {
    VStack(spacing: 20) {
      Text("Voice message").font(.headline)
      if ready {
        SoundBar(url: file, audio: client.audio)
      } else if recording {
        Label(clockText(elapsed), systemImage: "waveform").font(.title.monospacedDigit()).foregroundStyle(.red)
      } else if error.isEmpty {
        ProgressView()
      } else { Text(error).foregroundStyle(.orange) }
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
        Spacer()
        if recording || ready {
          Button("Send", systemImage: "arrow.up.circle.fill") {
            guard client.online, client.active, client.selected == session, !sent else { return }
            if recording { finish() }
            guard ready else { return }
            client.audio.stop()
            client.attachment = file
            client.submit()
            sent = true
            dismiss()
          }
          .accessibilityIdentifier("sendVoice")
          .buttonStyle(.borderedProminent)
          .disabled(!client.online || client.selected != session || sent)
        }
      }
    }.padding(24)
    .presentationDetents([.height(260)])
    .task { await begin() }
    .onChange(of: phase) { _, value in if value == .background { dismiss() } }
    .onChange(of: client.selected) { _, key in if key != session { dismiss() } }
    .onDisappear {
      client.audio.stop()
      if recorder != nil { finish() }
      if !sent { try? FileManager.default.removeItem(at: file) }
    }
  }

  private func finish() {
    recording = false
    recorder?.stop()
    recorder = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    ready = ((try? AVAudioPlayer(contentsOf: file).duration) ?? 0) > 0
    if !ready { error = "No audio recorded. Please try again." }
  }

  private func begin() async {
    client.audio.stop()
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      #if targetEnvironment(simulator) && DEBUG
        if let source = ProcessInfo.processInfo.environment["VT_TEST_AUDIO"],
          let data = Data(base64Encoded: source) {
          try data.write(to: file)
          recording = true
          return
        }
      #endif
      guard await AVAudioApplication.requestRecordPermission() else {
        error = "Allow microphone access in Settings → Privacy & Security → Microphone."
        return
      }
      guard !Task.isCancelled, client.active, client.selected == session else { return }
      let audioSession = AVAudioSession.sharedInstance()
      try audioSession.setCategory(.record, mode: .default)
      try audioSession.setActive(true)
      let input = try AVAudioRecorder(url: file, settings: settings)
      guard input.record(forDuration: 600) else { throw CocoaError(.fileWriteUnknown) }
      recorder = input
      recording = true
      while !Task.isCancelled && recorder != nil {
        elapsed = input.currentTime
        if !input.isRecording { finish(); break }
        try? await Task.sleep(for: .milliseconds(150))
      }
    } catch {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      self.error = error.localizedDescription
    }
  }
}
