import AppKit
import Foundation
import QuartzCore

/// The time the frame being drawn will be on screen (set by LiveCanvasView around each draw), in
/// CACurrentMediaTime seconds (the same clock as audio host times). Views fall back to "now".
@MainActor
enum FrameClock {
    static var target: CFTimeInterval?
    static var now: CFTimeInterval { target ?? CACurrentMediaTime() }
}

/// Developer probe (PULSE_JITTER=1): how steadily each scrolling lane moves, in points.
/// Per frame: the scroll position (track time) and the scale (points per track second) of each deck.
@MainActor
final class JitterProbe {
    static let shared: JitterProbe? = ProcessInfo.processInfo.environment["PULSE_JITTER"] != nil ? JitterProbe() : nil

    private struct Sample { var frame: Double; var time: Double; var pps: Double }
    private var samples: [[Sample]] = [[], []]
    private var started: Double?
    private var reported = false

    /// Steady state only: recording starts 4 s after the first frame (loads, start, sync snap)
    func record(deck: Int, time: Double, pps: Double) {
        guard !reported else { return }
        let now = FrameClock.now
        if started == nil { started = now }
        guard now - started! > 4 else { return }
        samples[deck].append(Sample(frame: now, time: time, pps: pps))
        if samples[0].count >= 600 && samples[1].count >= 600 { report() }
    }

    /// PULSE_JITTER=repeat: a report every 600 frames
    private let repeating = ProcessInfo.processInfo.environment["PULSE_JITTER"] == "repeat"

    private func report() {
        defer {
            if repeating {
                reported = false
                samples = [[], []]
            }
        }
        reported = true
        var lines = ["jitter over 600 frames (points; 800 pt = a feature 800 pt from the playhead):"]
        for (d, s) in samples.enumerated() {
            // scroll: track time advanced vs the time the frames are apart, at the average speed
            var resid: [Double] = []
            var scale: [Double] = []
            let rate = (s.last!.time - s.first!.time) / max(1e-9, s.last!.frame - s.first!.frame)
            for i in 1..<s.count {
                let df = s[i].frame - s[i - 1].frame, dt = s[i].time - s[i - 1].time
                guard df > 0, abs(dt) < 1 else { continue }
                resid.append((dt - rate * df) * s[i].pps)
                scale.append((s[i].pps - s[i - 1].pps) / s[i - 1].pps * 800)
            }
            func rms(_ v: [Double]) -> Double { (v.map { $0 * $0 }.reduce(0, +) / Double(max(1, v.count))).squareRoot() }
            let frames = s.map(\.frame)
            let gaps = zip(frames.dropFirst(), frames).map { ($0 - $1) * 1000 }
            let period = 1000 / Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
            let missed = gaps.filter { $0 > period * 1.5 }.count
            lines.append(String(format: "  deck %d: scroll %.2f pt rms (max %.2f), scale at 800 pt %.2f pt rms (max %.2f), frame gap %.1f–%.1f ms, %d of %d frames late (display %d Hz)",
                                d + 1, rms(resid), resid.map(abs).max() ?? 0, rms(scale), scale.map(abs).max() ?? 0,
                                gaps.min() ?? 0, gaps.max() ?? 0, missed, gaps.count, NSScreen.main?.maximumFramesPerSecond ?? 0))
        }
        let text = lines.joined(separator: "\n")
        FileHandle.standardError.write((text + "\n").data(using: .utf8)!)
    }
}
