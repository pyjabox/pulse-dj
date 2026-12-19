import AppKit
import SwiftUI

/// Rotary knob: drag vertically (150 pt = full range, Shift = fine), double-click resets.
/// Bipolar knobs snap to the centre within ±2.5 %.
struct Knob: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -1...1
    var defaultValue: Double = 0
    var label: String
    var color: RGBA = Theme.text
    var size: CGFloat = 38
    var format: (Double) -> String = { String(format: "%+.0f", $0 * 100) }

    @State private var dragStart: Double?

    private var bipolar: Bool { range.lowerBound < 0 && range.upperBound > 0 }
    private var norm: Double { (value - range.lowerBound) / (range.upperBound - range.lowerBound) }

    var body: some View {
        VStack(spacing: 2) {
            Canvas { ctx, sz in
                let c = CGPoint(x: sz.width / 2, y: sz.height / 2)
                let r = min(sz.width, sz.height) / 2 - 3
                let start = Angle.degrees(135), sweep = 270.0
                var track = Path()
                track.addArc(center: c, radius: r, startAngle: start, endAngle: .degrees(135 + sweep), clockwise: false)
                ctx.stroke(track, with: .color(Theme.line.color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                let from = bipolar ? 0.5 : 0.0
                let a0 = 135 + sweep * min(from, norm), a1 = 135 + sweep * max(from, norm)
                if a1 - a0 > 0.5 {
                    var arc = Path()
                    arc.addArc(center: c, radius: r, startAngle: .degrees(a0), endAngle: .degrees(a1), clockwise: false)
                    ctx.stroke(arc, with: .color(color.color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                let body = Path(ellipseIn: CGRect(x: c.x - r + 5, y: c.y - r + 5, width: 2 * (r - 5), height: 2 * (r - 5)))
                ctx.fill(body, with: .color(Theme.panel2.color))
                let a = (135 + sweep * norm) * .pi / 180
                var needle = Path()
                needle.move(to: CGPoint(x: c.x + cos(a) * (r - 13), y: c.y + sin(a) * (r - 13)))
                needle.addLine(to: CGPoint(x: c.x + cos(a) * (r - 5), y: c.y + sin(a) * (r - 5)))
                ctx.stroke(needle, with: .color(Theme.text.color), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }
            .frame(width: size, height: size)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if dragStart == nil { dragStart = value }
                        let fine = NSEvent.modifierFlags.contains(.shift)
                        let span = range.upperBound - range.lowerBound
                        var v = dragStart! - Double(g.translation.height) / (fine ? 450 : 150) * span
                        v = min(range.upperBound, max(range.lowerBound, v))
                        if bipolar && abs(v - defaultValue) < span * 0.025 { v = defaultValue }
                        value = v
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = defaultValue })
            Text(label)
                .font(Theme.ui(9, .semibold))
                .foregroundStyle(Theme.dim.color)
        }
        .help("\(label) \(format(value)) — drag, Shift = fine, double-click = reset")
    }
}

/// Vertical channel fader
struct VFader: View {
    @Binding var value: Double
    var color: RGBA
    var height: CGFloat = 130

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let capH: CGFloat = 16
            let y = (1 - value) * (h - capH)
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.bg.color).frame(width: 5).frame(maxHeight: .infinity)
                RoundedRectangle(cornerRadius: 2).fill(color.alpha(0.55).color)
                    .frame(width: 5, height: max(0, h - y - capH / 2)).offset(y: y + capH / 2)
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Theme.text.color, Theme.dim.color], startPoint: .top, endPoint: .bottom))
                    .frame(width: 30, height: capH)
                    .overlay(Rectangle().fill(Theme.bg.color).frame(height: 2))
                    .offset(y: y)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                value = min(1, max(0, 1 - Double((g.location.y - capH / 2) / (h - capH))))
            })
        }
        .frame(width: 36, height: height)
    }
}

/// Horizontal slider with a centre detent (tempo, crossfader)
struct HSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -1...1
    var color: RGBA
    var resetValue: Double = 0
    var height: CGFloat = 22
    var capWidth: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let n = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let x = n * (w - capWidth)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.bg.color).frame(height: 4)
                Rectangle().fill(Theme.faint.color).frame(width: 1, height: height * 0.6).offset(x: w / 2)
                RoundedRectangle(cornerRadius: 3).fill(color.color).frame(width: capWidth, height: height).offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let t = min(1, max(0, Double((g.location.x - capWidth / 2) / (w - capWidth))))
                var v = range.lowerBound + t * (range.upperBound - range.lowerBound)
                if abs(v - resetValue) < (range.upperBound - range.lowerBound) * 0.012 { v = resetValue }
                value = v
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = resetValue })
        }
        .frame(height: height)
    }
}

/// Dark pad button; `active` lights it in `color`
struct PadStyle: ButtonStyle {
    var color: RGBA = Theme.text
    var active = false
    var width: CGFloat? = nil
    var height: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.ui(10, .bold))
            .foregroundStyle(active ? Theme.bg.color : color.color)
            .frame(width: width, height: height)
            .frame(minWidth: width == nil ? 30 : nil)
            .padding(.horizontal, width == nil ? 6 : 0)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(active ? color.color : (configuration.isPressed ? Theme.line.color : Theme.panel2.color))
            )
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.alpha(active ? 0 : 0.35).color, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// A pad that reports press and release (CUE, pitch bend)
struct HoldPad<Label: View>: View {
    var color: RGBA = Theme.text
    var active = false
    var width: CGFloat? = nil
    var height: CGFloat = 26
    let down: () -> Void
    let up: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var pressed = false

    var body: some View {
        label()
            .font(Theme.ui(10, .bold))
            .foregroundStyle(active || pressed ? Theme.bg.color : color.color)
            .frame(width: width, height: height)
            .frame(minWidth: width == nil ? 30 : nil)
            .padding(.horizontal, width == nil ? 6 : 0)
            .background(RoundedRectangle(cornerRadius: 5).fill(active || pressed ? color.color : Theme.panel2.color))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.alpha(0.35).color, lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed {
                        pressed = true
                        down()
                    }
                }
                .onEnded { _ in
                    pressed = false
                    up()
                })
    }
}

/// Small rounded tag
struct Tag: View {
    let text: String
    var color: RGBA = Theme.dim
    var filled = false
    /// Fixed text width for values that change (nothing around them moves)
    var width: CGFloat? = nil

    var body: some View {
        Text(text)
            .font(Theme.ui(9, .bold))
            .monospacedDigit()
            .frame(width: width)
            .foregroundStyle(filled ? Theme.bg.color : color.color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(filled ? color.color : color.alpha(0.12).color))
    }
}

/// A horizontal strip that also scrolls with a mouse's vertical wheel (SwiftUI's horizontal ScrollView
/// only follows sideways swipes and Shift + wheel on macOS). Native momentum and bounce.
struct HorizontalWheelScroll<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> WheelScrollView {
        let v = WheelScrollView()
        v.hasHorizontalScroller = false
        v.hasVerticalScroller = false
        v.drawsBackground = false
        v.contentView.drawsBackground = false
        v.verticalScrollElasticity = .none
        v.horizontalScrollElasticity = .allowed
        v.horizontalLineScroll = 30
        v.documentView = NSHostingView(rootView: content())
        return v
    }

    func updateNSView(_ v: WheelScrollView, context: Context) {
        (v.documentView as? NSHostingView<Content>)?.rootView = content()
        v.needsLayout = true
    }
}

final class WheelScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let d = documentView else { return }
        let size = NSSize(width: d.fittingSize.width, height: contentSize.height)
        if d.frame.size != size { d.setFrameSize(size) }
    }

    override func scrollWheel(with event: NSEvent) {
        // mostly vertical (a mouse wheel): scroll sideways; sideways swipes stay native
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let doc = documentView else {
            return super.scrollWheel(with: event)
        }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * horizontalLineScroll
        let maxX = max(0, doc.frame.width - contentView.bounds.width)
        let x = min(maxX, max(0, contentView.bounds.origin.x - step))
        contentView.scroll(to: NSPoint(x: x, y: contentView.bounds.origin.y))
        reflectScrolledClipView(contentView)
    }
}

/// 🎧: 30 s of the track in the headphones only, from its hook (⌥-click: its intro); again to stop. Without a
/// headphone output it opens Audio Outputs.
struct ListenButton: View {
    let app: AppModel
    let track: LibraryTrack
    var width: CGFloat = 22
    var height: CGFloat = 18

    var body: some View {
        let listen = app.listen
        let on = listen.isListening(track.id)
        Button {
            guard listen.ready else {
                app.showAudioSettings = true
                return
            }
            listen.toggle(track, part: NSEvent.modifierFlags.contains(.option) ? .intro : .hook)
        } label: {
            if on && listen.loading {
                ProgressView().controlSize(.mini).scaleEffect(0.6)
            } else if on {
                TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                    ZStack {
                        Circle().stroke(Theme.bg.alpha(0.3).color, lineWidth: 1.5)
                        Circle().trim(from: 0, to: listen.progress)
                            .stroke(Theme.bg.color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Image(systemName: "stop.fill").font(.system(size: 5, weight: .bold))
                    }
                    .frame(width: 12, height: 12)
                }
            } else {
                Image(systemName: "headphones")
            }
        }
        .buttonStyle(PadStyle(color: listen.ready ? Theme.amber : Theme.faint, active: on, width: width, height: height))
        .help(!listen.ready ? "Listen in the headphones: set up a headphone output first (opens Audio Outputs)"
              : on ? "Stop listening"
              : "Listen in the headphones only: 30 s from the hook (⌥-click: the intro). The room doesn't hear it")
    }
}
