import PulseAudio
import SwiftUI

struct DualWaveformView: View {
    @Bindable var app: AppModel
    @AppStorage("showRemaining") private var showRemaining = true

    var body: some View {
        HStack(spacing: 0) {
            wing(app.deck(.a))
            LiveCanvas(background: RGBA(hex: 0x07090D), fps: app.anyPlaying ? 120 : 30) { r, size in WaveDraw.dual(app, &r, size) }
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 4) {
                        Button("−") { app.zoom = max(40, app.zoom - 24) }
                        Button("+") { app.zoom = min(220, app.zoom + 24) }
                    }
                    .buttonStyle(PadStyle(color: Theme.dim, width: 22, height: 18))
                    .padding(4)
                }
            wing(app.deck(.b))
        }
        .frame(height: 150)
        .background(Theme.panel.color)
    }

    private func wing(_ deck: DeckModel) -> some View {
        VStack(alignment: .center, spacing: 6) {
            Text(deck.id == .a ? "1" : "2")
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .foregroundStyle(Theme.bg.color)
                .frame(width: 22, height: 22)
                .background(Circle().fill(deck.color.color))
            Cover(url: deck.track?.coverURL, size: 46)
            TimelineView(.animation(minimumInterval: 1 / 15, paused: !deck.playing)) { _ in
                let _ = deck.idleTime
                let c = deck.clock()
                let dur = deck.track?.duration ?? 0
                Text(deck.track == nil ? "--:--" : (showRemaining ? "-" + formatTime(dur - c.time) : formatTime(c.time)))
                    .font(Theme.mono(12, .bold))
                    .foregroundStyle((showRemaining && dur - c.time < 30 && deck.playing ? Theme.deckB : Theme.text).color)
            }
            .onTapGesture { showRemaining.toggle() }
            .help("Click: remaining / elapsed")
        }
        .frame(width: 92)
    }
}

struct Cover: View {
    let url: URL?
    var size: CGFloat

    var body: some View {
        Group {
            if let img = CoverCache.shared.image(url) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundStyle(Theme.faint.color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.panel2.color)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
