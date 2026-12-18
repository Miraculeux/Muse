import SwiftUI

struct MuseNowPlaying<Controls: View>: View {
    @ObservedObject var model: MuseModel
    let song: Song
    @ObservedObject var clock: MusePlaybackClock
    let lyrics: TimedLyrics?
    let close: () -> Void
    let controls: Controls
    @GestureState private var draft: Double?
    @State private var lyricPointerY: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let seconds = draft ?? clock.seconds
        GeometryReader { proxy in
            let size = proxy.size
            let diameter = min(size.width * 0.61, size.height * 0.94)
            let fontSize = min(32, max(19, size.height * 0.031))
            ZStack(alignment: .topLeading) {
                MuseRecord(cover: song.cover, spinning: model.playing && !reduceMotion)
                    .id(song.id)
                    .frame(width: diameter, height: diameter)
                    .position(x: size.width * 0.92, y: size.height * 0.15)
                    .allowsHitTesting(false)

                Button(action: close) {
                    Image(systemName: "chevron.down").font(.headline)
                        .frame(width: 32, height: 32).background(.white.opacity(0.48), in: Circle())
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .help(L10n.text("player.collapse")).accessibilityLabel(L10n.text("player.collapse"))
                    .padding(20)

                VStack(alignment: .leading, spacing: fontSize * 0.4) {
                    Text(song.museTitle).font(.system(size: fontSize, weight: .semibold))
                    Text(song.museArtist).font(.system(size: fontSize * 0.8)).foregroundStyle(.secondary)
                    if let lyrics {
                        MuseLyricScroller(lyrics: lyrics, active: lyrics.index(at: seconds), duration: clock.duration,
                                           fontSize: fontSize, gutter: size.width * 0.10, pointerY: lyricPointerY,
                                           seek: { model.seekLyric($0, songID: song.id, play: false) },
                                           play: { model.seekLyric($0, songID: song.id, play: true) })
                            .id(song.id)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let point): lyricPointerY = point.y
                                case .ended: lyricPointerY = nil
                                }
                            }
                            .onDisappear { lyricPointerY = nil }
                            .padding(.leading, -size.width * 0.10)
                            .padding(.top, fontSize * 0.6)
                    } else {
                        Label(L10n.text("player.noLyrics"), systemImage: "quote.bubble")
                            .font(.title3).foregroundStyle(.secondary).padding(.top, fontSize * 2)
                        Spacer()
                    }
                }
                .lineLimit(1)
                .frame(width: size.width * 0.49, height: size.height * 0.65, alignment: .topLeading)
                .padding(.leading, size.width * 0.10)
                .padding(.top, size.height * 0.13)

                VStack(spacing: 6) {
                    controls
                    MuseTimeline(model: model, duration: clock.duration, seconds: seconds, draft: $draft)
                        .id(song.id).frame(width: min(650, size.width * 0.46))
                }
                .padding(.horizontal, 34).padding(.bottom, 14)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
        }
        .background { MuseBackdrop() }
        .accentColor(.museCoral)
        .environment(\.colorScheme, .light)
    }
}

extension Color {
    static let museCoral = Color(red: 0.94, green: 0.27, blue: 0.34)
}

struct MuseBackdrop: View {
    var body: some View {
        MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.42, 0.52], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1]
            ], colors: [
                Color(red: 1, green: 0.92, blue: 0.91), Color(red: 0.98, green: 0.84, blue: 0.86), .pink.opacity(0.38),
                .indigo.opacity(0.20), .purple.opacity(0.16), Color(red: 1, green: 0.84, blue: 0.84),
                .blue.opacity(0.22), Color(red: 0.96, green: 0.89, blue: 0.93), Color(red: 1, green: 0.93, blue: 0.92)
            ])
            .background(.white)
            .ignoresSafeArea()
    }
}

struct MuseLyricScroller: View {
    let lyrics: TimedLyrics
    let active: Int?
    let duration: Double
    let fontSize: CGFloat
    let gutter: CGFloat
    let pointerY: CGFloat?
    let seek: (Double) -> Void
    let play: (Double) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var browsing = false
    @State private var scrollOffset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let spacing = max(fontSize * 1.9, proxy.size.height / 8)
            let margin = max(0, proxy.size.height - spacing)
            let top = margin * 0.31
            let anchor = UnitPoint(x: 0.5, y: 0.31)
            // The pointer can stay still while a different line scrolls beneath it.
            let hovered = pointerY.map { Int(floor(($0 + scrollOffset - top) / spacing)) }
            ScrollViewReader { scroll in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(lyrics.lines.indices, id: \.self) { index in
                            row(index, spacing: spacing, hovered: hovered == index)
                        }
                    }
                    .padding(.top, top)
                    .padding(.bottom, margin - top)
                }
                .scrollIndicators(.hidden)
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, offset in
                    scrollOffset = offset
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting || phase == .tracking { browsing = true }
                    if phase == .idle && pointerY == nil { browsing = false }
                }
                .onChange(of: pointerY == nil) { _, outside in
                    if outside { browsing = false }
                }
                .onChange(of: browsing ? nil : (active ?? 0), initial: true) { previous, target in
                    guard let target else { return }
                    withAnimation(reduceMotion || previous == target ? nil : .easeInOut(duration: 0.32)) {
                        scroll.scrollTo(target, anchor: anchor)
                    }
                }
                .onChange(of: proxy.size.height) { _, _ in
                    if !browsing { scroll.scrollTo(active ?? 0, anchor: anchor) }
                }
            }
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14),
                                     .init(color: .black, location: 0.78), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
    }

    private func row(_ index: Int, spacing: CGFloat, hovered: Bool) -> some View {
        let line = lyrics.lines[index]
        let time = max(0, line.time)
        let selectable = !line.text.isEmpty && (duration <= 0 || time < duration)
        let current = active == index
        let stamp = (time < 600 ? "0" : "") + museTime(time)
        let playLabel = L10n.text("player.playFrom", stamp)
        let start = {
            browsing = false
            play(time)
        }
        return HStack(spacing: 0) {
            Color.clear.frame(width: gutter, height: spacing).overlay {
                if hovered && selectable {
                    Button(action: start) {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill").font(.caption2)
                            Text(verbatim: stamp).font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain).accessibilityLabel(playLabel)
                }
            }
            Button {
                browsing = false
                seek(time)
            } label: {
                Text(verbatim: line.text)
                    .font(.system(size: fontSize, weight: current ? .bold : .medium))
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Color.primary.opacity(current ? 0.92 : hovered ? 0.74 : 0.46))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: spacing).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAction(named: Text(playLabel), start)
            .accessibilityAddTraits(current ? .isSelected : [])
        }
        .contentShape(Rectangle())
        .disabled(!selectable)
        .accessibilityHidden(line.text.isEmpty)
    }
}

struct MuseRecord: View {
    let cover: URL?
    let spinning: Bool
    @State private var elapsed: TimeInterval = 0
    @State private var started: TimeInterval?

    var body: some View {
        GeometryReader { proxy in
            let side = proxy.size.width
            ZStack {
                Circle().fill(Color(red: 0.91, green: 0.32, blue: 0.37))
                    .shadow(color: .red.opacity(0.25), radius: side * 0.065)
                Circle().fill(AngularGradient(colors: [.clear, .white.opacity(0.42), .clear, .black.opacity(0.09),
                                                       .clear, .white.opacity(0.36), .clear], center: .center))
                Canvas { context, size in
                    for groove in 0..<52 {
                        let inset = side * (0.008 + Double(groove) * 0.003)
                        let ring = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
                        context.stroke(Path(ellipseIn: ring), with: .color(.white.opacity(groove % 7 == 0 ? 0.26 : 0.12)),
                                       lineWidth: groove % 7 == 0 ? 1.4 : 0.6)
                    }
                }
                Circle().fill(Color(red: 0.84, green: 0.29, blue: 0.34)).scaleEffect(0.67)
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !spinning)) { _ in
                    let time = elapsed + (started.map { CACurrentMediaTime() - $0 } ?? 0)
                    MuseCover(url: cover, radius: 0)
                        .frame(width: side * 0.60, height: side * 0.60)
                        .clipShape(Circle())
                        .rotationEffect(.degrees(time * 12))
                }
            }
        }
        .onChange(of: spinning, initial: true) { _, running in
            let now = CACurrentMediaTime()
            if let started { elapsed += now - started }
            started = running ? now : nil
        }
        .accessibilityHidden(true)
    }
}
