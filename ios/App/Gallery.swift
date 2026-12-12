import AVKit
import ImageIO
import QuickLook
import SwiftUI

struct GallerySelection: Identifiable {
  let id: String
}

struct SessionGallery: View {
  @EnvironmentObject private var client: Client
  @Environment(\.dismiss) private var dismiss
  @State private var original: URL?
  @State private var source: String

  init(source: String) {
    _source = State(initialValue: source)
  }

  var body: some View {
    // The bridge appends in time order. A finger moving right reveals an older page.
    let files = client.state.rows("media").filter { $0.isGalleryMedia && client.downloaded[$0.source]?.isSound != true }
    VStack(spacing: 0) {
      HStack {
        Button { dismiss() } label: {
          Image(systemName: "xmark").frame(width: 44, height: 44)
        }.accessibilityLabel("Close gallery")
        Spacer()
        if let index = files.firstIndex(where: { $0.source == source }) {
          VStack(spacing: 3) {
            Text(files[index].str("name")).lineLimit(1).truncationMode(.middle)
            Text("\(index + 1) / \(files.count)").font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        if let url = client.downloaded[source] {
          Button { original = url } label: {
            Image(systemName: "doc.viewfinder").frame(width: 44, height: 44)
          }.accessibilityLabel("Quick Look")
          ShareLink(item: url) {
            Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
          }
        } else { Color.clear.frame(width: 44, height: 44) }
      }.padding(.horizontal)
      TabView(selection: $source) {
        ForEach(files, id: \.source) { file in
          Group {
            if let url = client.downloaded[file.source] {
              if ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
                MoviePage(url: url, active: file.source == source).id(url)
              } else {
                PhotoPage(url: url).id(url)
              }
            } else if let error = client.mediaErrors[file.source] {
              ContentUnavailableView {
                Label("Media unavailable", systemImage: "photo")
              } description: {
                Text(error)
              } actions: {
                Button("Download") { client.load(file, automatic: false) }
              }
            } else {
              ProgressView()
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .tag(file.source)
        }
      }
      .tabViewStyle(.page(indexDisplayMode: .never))
      .environment(\.layoutDirection, .leftToRight)
      .task(id: source) {
        if let file = files.first(where: { $0.source == source }) {
          client.load(file, automatic: true)
        }
      }
    }
    .quickLookPreview($original)
    .background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark).tint(.white)
  }
}

private func dismissesMedia(_ delta: CGSize) -> Bool {
  abs(delta.height) > 70 && abs(delta.height) > abs(delta.width) * 1.5
}

private struct MovieDismiss: UIGestureRecognizerRepresentable {
  let close: () -> Void
  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
      guard let pan = gesture as? UIPanGestureRecognizer else { return false }
      let v = pan.velocity(in: pan.view)
      return abs(v.y) > 1.5 * abs(v.x)
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
  }
  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.maximumNumberOfTouches = 1
    pan.cancelsTouchesInView = false
    pan.delegate = context.coordinator
    return pan
  }
  func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
    guard pan.state == .ended else { return }
    let delta = pan.translation(in: pan.view)
    if dismissesMedia(CGSize(width: delta.x, height: delta.y)) { close() }
  }
}

private struct MoviePage: View {
  @EnvironmentObject private var client: Client
  let url: URL
  let active: Bool
  @State private var player: AVPlayer?

  var body: some View {
    VideoPlayer(player: player)
      .gesture(MovieDismiss { if active { client.gallery = nil } })
      .onAppear { if player == nil { player = AVPlayer(url: url) } }
      .onChange(of: active) { _, visible in if !visible { player?.pause() } }
      .onDisappear { player?.pause() }
  }
}

private struct PhotoPage: View {
  let url: URL
  @State private var photo: UIImage?
  @State private var failed = false

  var body: some View {
    Group {
      if let photo {
        ZoomPhoto(image: photo)
      } else if failed {
        ContentUnavailableView("Open in Quick Look", systemImage: "doc.viewfinder")
      } else {
        ProgressView()
      }
    }.task(id: url) {
      guard photo == nil else { return }
      let result = await Task.detached(priority: .userInitiated) { [url] () -> UIImage? in
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3072,
          ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
      }.value
      guard !Task.isCancelled else { return }
      photo = result
      failed = result == nil
    }
  }
}

private struct ZoomPhoto: UIViewRepresentable {
  @EnvironmentObject private var client: Client
  let image: UIImage

  final class Scroll: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let photo = UIImageView()
    var close: (() -> Void)?
    lazy var verticalPan = UIPanGestureRecognizer(target: self, action: #selector(swipeVertical))
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
      gestureRecognizer === verticalPan
    }
    @objc func swipeVertical() {
      guard verticalPan.state == .ended, zoomScale <= 1, !isZooming else { return }
      let delta = verticalPan.translation(in: self)
      if dismissesMedia(CGSize(width: delta.x, height: delta.y)) { close?() }
    }
    override func layoutSubviews() {
      super.layoutSubviews()
      if zoomScale == 1 && photo.frame != bounds { photo.frame = bounds }
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
      panGestureRecognizer.isEnabled = zoomScale > 1
      verticalPan.isEnabled = zoomScale <= 1
    }
    @objc func toggleZoom(_ tap: UITapGestureRecognizer) {
      if zoomScale > 1 { setZoomScale(1, animated: true); return }
      let point = tap.location(in: photo)
      let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
      zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                      width: size.width, height: size.height), animated: true)
    }
  }

  func makeUIView(context: Context) -> Scroll {
    let scroll = Scroll()
    scroll.close = { [weak client] in client?.gallery = nil }
    scroll.verticalPan.maximumNumberOfTouches = 1
    scroll.verticalPan.delegate = scroll
    scroll.addGestureRecognizer(scroll.verticalPan)
    scroll.maximumZoomScale = 5
    scroll.delegate = scroll
    scroll.panGestureRecognizer.isEnabled = false
    scroll.photo.contentMode = .scaleAspectFit
    scroll.photo.image = image
    scroll.addSubview(scroll.photo)
    let tap = UITapGestureRecognizer(target: scroll, action: #selector(Scroll.toggleZoom))
    tap.numberOfTapsRequired = 2
    scroll.addGestureRecognizer(tap)
    return scroll
  }
  func updateUIView(_ scroll: Scroll, context: Context) {}
}
