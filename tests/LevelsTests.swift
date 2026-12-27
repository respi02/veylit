// The music bars: which bar answers to which sound, whose sound it is, how they move and their colours.
import AppKit

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }

let rate = 48_000.0
/// Feeds sound in the pieces Core Audio uses and returns the levels after each one.
func play(_ a: inout BandAnalyzer, seconds: Double, _ sample: (Double) -> Double) -> [[Float]] {
    var out: [[Float]] = [], t = 0
    while Double(t) < seconds * rate {
        let piece = (0..<512).map { Float(sample(Double(t + $0) / rate)) }
        piece.withUnsafeBufferPointer { a.add($0) }
        out.append(a.levels); t += 512
    }
    return out
}
func tone(_ hz: Double, _ gain: Double = 0.5) -> (Double) -> Double { { sin(2 * .pi * hz * $0) * gain } }

print("Bars")
for (bar, hz) in [50.0, 170, 430, 1100, 2900, 7500].enumerated() {
    var a = BandAnalyzer(bands: 6, sampleRate: rate)
    let l = play(&a, seconds: 0.5, tone(hz)).last!
    check(l[bar] > 0.6 && l.enumerated().allSatisfy { $0.offset == bar || $0.element < 0.1 }, "\(Int(hz)) Hz moves bar \(bar + 1) only")
}
var silent = BandAnalyzer(bands: 6, sampleRate: rate)
check(play(&silent, seconds: 0.5) { _ in 0 }.last! == [0, 0, 0, 0, 0, 0], "silence leaves every bar down")

// Four kicks a second, 60 ms each.
func kick(_ gain: Double) -> (Double) -> Double { { t in t.truncatingRemainder(dividingBy: 0.25) < 0.06 ? sin(2 * .pi * 70 * t) * gain : 0 } }
var tops: [Float] = []
for gain in [0.8, 0.1] {
    var a = BandAnalyzer(bands: 6, sampleRate: rate)
    let bass = play(&a, seconds: 3, kick(gain)).suffix(94).map { $0[0] }
    tops.append(bass.max()!)
    check(bass.max()! > 0.2 && bass.min()! < bass.max()! / 4, "a beat is visible \(gain > 0.5 ? "when loud" : "when quiet")")
}
check(tops[1] < tops[0] * 0.8, "quiet music stays lower than loud music")
var odd = BandAnalyzer(bands: 6, sampleRate: 8_000)
[Float](repeating: 0.1, count: 5000).withUnsafeBufferPointer { odd.add($0) }
check(odd.levels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "low sample rates and long buffers are fine")

print("Whose sound")
check(AudioProcesses.isPart("com.apple.Music", of: "com.apple.Music"), "an app is itself")
check(AudioProcesses.isPart("com.google.Chrome.helper", of: "com.google.chrome"), "a browser's helper belongs to it")
check(!AudioProcesses.isPart("com.apple.MusicOther", of: "com.apple.Music"), "a similar name does not")
check(!AudioProcesses.isPart("", of: "") && AudioProcesses.of("").isEmpty, "no app means nobody")

print("Motion")
var level: CGFloat = 0, speed: CGFloat = 0, path: [CGFloat] = []
for _ in 0..<60 { BarSpring.step(&level, &speed, to: 0.6, dt: 1 / 60); path.append(level) }
check(path[8] > 0.45, "a bar answers a beat within 150 ms")
check(path.max()! > 0.601 && path.max()! < 0.66, "and goes just past it")
check(abs(path.last! - 0.6) < 0.002, "then comes to rest")
var late: CGFloat = 0, lateSpeed: CGFloat = 0
for _ in 0..<40 { BarSpring.step(&late, &lateSpeed, to: 1, dt: 0.1) }
check(abs(late - 1) < 0.01, "late frames don't throw it off")

print("Colours")
func art(_ paint: (CGContext) -> Void) -> NSImage {
    let c = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    paint(c); return NSImage(cgImage: c.makeImage()!, size: NSSize(width: 300, height: 300))
}
func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [CGFloat] {
    let c = NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
    return [c.redComponent, c.greenComponent, c.blueComponent]
}
func light(_ c: [CGFloat]) -> CGFloat { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }
let halves = BarColors.of(art { c in
    c.setFillColor(CGColor(srgbRed: 0.5, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 150, height: 300))
    c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0.5, alpha: 1)); c.fill(CGRect(x: 150, y: 0, width: 150, height: 300))
})!
let left = pixel(halves, 0, 1), right = pixel(halves, 5, 1)
check(left[0] > left[2] + 0.2 && right[2] > right[0] + 0.2, "each side keeps the colour of its part of the artwork")
check(light(left) > 0.48 && light(right) > 0.48, "dark artwork is lifted")
let upright = BarColors.of(art { c in
    c.setFillColor(CGColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
    c.setFillColor(CGColor(srgbRed: 0.9, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 150, width: 300, height: 150))
})!
check(pixel(upright, 2, 0)[0] > pixel(upright, 2, 3)[0], "the top of the artwork stays on top")
check(light(pixel(BarColors.of(art { _ in })!, 0, 0)) > 0.48, "black artwork still gives visible bars")

print(failures == 0 ? "All level checks passed." : "\(failures) failed."); exit(failures == 0 ? 0 : 1)
