# Native macOS frontend (experimental)

macOS 14+ on Apple Silicon. SwiftUI, AppKit and AVKit; no WebKit or web frontend.
The terminal client and GUI share the Rust Gateway/state core in `src/shared.rs`.
The GUI uses a bundled `veyterm-gui-bridge` child process over private NDJSON pipes,
not a TCP service. The `cli` Cargo feature gates terminal UI dependencies.

## Build and launch

```sh
bash macos/build.sh
target/macos/Veyterm.app/Contents/MacOS/veyterm-macos HOST --tls-sha256 PIN
```

Pass credentials through `VEYTERM_TOKEN`, not command-line arguments. Finder
launch offers a connection dialog; the token is not persisted. The bundle is
ad-hoc signed, not notarized. Rust builds use release; Swift uses optimization.
Optional local icon: `macos/assets/veyterm.png` (ignored by Git).
Use `--agent-avatar PATH` and `--user-avatar PATH` for local avatar images.
Local launchers, credentials, artwork and generated test reports are not tracked.

## Interface

- Choose a session first, then work in a full-window conversation. Find starts
  focused; Tab selects the first row if none is selected. Cmd-K returns to sessions.
- Independent windows: Cmd-N creates, Cmd-W closes (last window quits).
  The system Window menu and Cmd-1 through Cmd-9 switch windows.
- Enter sends; Shift/Option-Enter inserts a newline. Composer height is adjustable.
- F2 models with filter; F3 thinking level; F4 cycles reasoning; F5 local verbose;
  F6 attachments; F7 emoji; F8 cancels. Escape also cancels outside popovers.
- Verbose is off by default; `--verbose` enables it. In GUI, only newly arriving
  shell blocks are automatically expanded. Existing disclosure choices stay intact.
- Empty `/attach` opens a file dialog. File drop, clipboard file/image paste,
  and attachment-path display are supported. Attachments are staged before send.
- Emoji: arrows navigate, Tab/Shift-Tab changes category. Enter inserts and closes;
  clicking inserts and keeps the picker open. Escape closes it.
- Native Markdown headings, tables, code copying and clickable HTTP(S)/mailto links.
  Markdown support is intentionally limited; HTML is not executed.
- New incoming image/video previews load automatically; history previews load on
  request. Videos never autoplay. Native save/open and context menus are available.
- Status above the composer shows endpoint, model, think/reas, verb/noverb,
  context usage and provider quota reset time. Older timestamps use YYYY-MM-DD.
- Scrolling up pauses following; PageUp/PageDown work from the composer.
  Sending or selecting Latest returns to the bottom. Preview growth follows only
  while following is enabled. There is no typing label/spinner in chat bubbles.

## Streaming and security

The shared state supports both message snapshots and projected `deltaText`
frames, including `replace`. Raw deltas accumulate before reasoning filtering.
The GUI updates history/live state atomically and retains bubble identity across
stream/final/history. Empty same-run stream projections retain the last visible
text until a nonempty replacement or terminal state arrives.

TLS pinning and reconnect/no-replay logic remain shared with CLI. Media downloads
forward bearer credentials only to the Gateway origin, reject redirects and
non-HTTPS URLs, and cap downloads at 512 MiB. GUI downloads use a private
per-process temporary directory. Credentials are not sent to GUI view state.

## Verification

41 release Rust tests and 91 native UI checks passed during development. Native
checks cover session selection, keyboard navigation, windows, media, scroll
following and stream handoff; some multimedia checks require local fixtures.
The owner accepted the final GUI build after interactive testing. Generated
reports, screenshots, recordings and standalone test scripts remain local.
