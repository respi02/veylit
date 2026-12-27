// The music bars, driven by the music itself.
//
//  1. While bars are on screen and something plays, a Core Audio process tap listens
//     to the app that is playing (never the microphone, never other apps).
//  2. Each buffer goes through an FFT and becomes one level per bar, bass on the left.
//  3. The bars read those levels once per frame. When nobody reads for two seconds
//     (paused, hidden, display asleep) the tap is taken down again.
//
// Sound is only measured. Nothing is kept, written to disk or sent anywhere.
// macOS asks for the "System Audio Recording" permission the first time. Without it
// macOS hands over silence, and the bars fall back to their looping animation.

import Accelerate
import AppKit
import CoreAudio
import os

// MARK: - Sound to levels

/// Turns samples into one level (0...1) per bar.
struct BandAnalyzer {
    static let size = 2048
    let bands: Int
    private(set) var levels: [Float]

    private let setup: vDSP.FFT<DSPSplitComplex>
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
    private let edges: [Int]
    private var history = [Float](repeating: 0, count: size)
    private var windowed = [Float](repeating: 0, count: size)
    private var real = [Float](repeating: 0, count: size / 2)
    private var imag = [Float](repeating: 0, count: size / 2)
    private var power = [Float](repeating: 0, count: size / 2)
    /// How far the song's loud moments sit below a loud song, in dB (0 or less).
    /// Rises at once and falls slowly, so it starts at the bottom.
    private var loudness = BandAnalyzer.quietest
    private let sampleRate: Double

    private static let lowest = 40.0, highest = 12_000.0
    private static let range: Float = 20          // dB between a dot and a full bar
    private static let full: Float = 2             // dB that fills the bass bar...
    private static let tilt: Float = -2            // ...and how much less each next bar needs, as music has less treble
    private static let quietest: Float = -30, loudnessFall: Float = 3   // dB, dB per second

    init(bands: Int, sampleRate: Double) {
        self.bands = bands
        self.sampleRate = sampleRate
        levels = [Float](repeating: 0, count: bands)
        setup = vDSP.FFT(log2n: vDSP_Length(log2(Double(Self.size))), radix: .radix2, ofType: DSPSplitComplex.self)!
        let top = min(Self.highest, sampleRate / 2)
        var bins = (0...bands).map { i -> Int in
            let hz = Self.lowest * pow(top / Self.lowest, Double(i) / Double(bands))
            return Int((hz * Double(Self.size) / sampleRate).rounded())
        }
        bins[0] = max(1, bins[0])
        for i in 1...bands { bins[i] = min(Self.size / 2, max(bins[i], bins[i - 1] + 1)) }
        edges = bins
    }

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        let count = min(samples.count, Self.size), keep = Self.size - count
        history.withUnsafeMutableBufferPointer { h in
            let base = h.baseAddress!
            memmove(base, base + count, keep * MemoryLayout<Float>.stride)
            memcpy(base + keep, samples.baseAddress! + (samples.count - count), count * MemoryLayout<Float>.stride)
        }
        measure(elapsed: Float(Double(samples.count) / sampleRate))
    }

    private mutating func measure(elapsed: Float) {
        vDSP.multiply(history, window, result: &windowed)
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                windowed.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(Self.size / 2)) }
                setup.forward(input: split, output: &split)
                split.imagp[0] = 0   // holds the Nyquist bin, which no bar uses
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(Self.size / 2))
            }
        }
        // A full-scale sine reads about 0 dB: 2x from the real FFT, N/2 bins, half lost to the window.
        let scale = pow(Float(Self.size) / 2, 2)
        var db = [Float](repeating: 0, count: bands)
        for b in 0..<bands {
            var sum: Float = 0
            power.withUnsafeBufferPointer { p in
                vDSP_sve(p.baseAddress! + edges[b], 1, &sum, vDSP_Length(edges[b + 1] - edges[b]))
            }
            let place = Float(b) * 5 / Float(max(1, bands - 1))   // the tilt is per bar when there are six
            db[b] = 10 * log10(max(sum / scale, 1e-12)) - (Self.full + Self.tilt * place)
        }
        loudness = max(Self.quietest, min(0, max(db.max()!, loudness - Self.loudnessFall * elapsed)))
        for b in 0..<bands {
            // Quiet songs get most of what they lack: still lively, still visibly quieter.
            let x = max(0, min(1, 1 + (db[b] - loudness * 0.65) / Self.range))
            levels[b] = x * sqrt(x)
        }
    }
}

// MARK: - Whose sound

enum AudioProcesses {
    private static let responsible: (@convention(c) (pid_t) -> pid_t)? = {
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(f, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    static var listAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Chrome plays through "com.google.Chrome.helper", so a dotted suffix still counts.
    static func isPart(_ id: String, of app: String) -> Bool {
        let id = id.lowercased(), app = app.lowercased()
        return !app.isEmpty && (id == app || id.hasPrefix(app + "."))
    }

    /// The Core Audio processes that make sound for an app.
    static func of(_ app: String) -> [AudioObjectID] {
        guard !app.isEmpty else { return [] }
        var address = listAddress, size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride).filter { object in
            if isPart(bundleID(object), of: app) { return true }
            // Safari plays through a shared WebKit process that only macOS can trace back to it.
            guard let pid = pid(object), let owner = responsible?(pid), owner > 0, owner != pid,
                  let id = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier else { return false }
            return isPart(id, of: app)
        }.sorted()
    }

    private static func bundleID(_ object: AudioObjectID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }

    private static func pid(_ object: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: pid_t = 0, size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}

// MARK: - The tap

/// Listens to a few processes through a private device that exists only while it runs.
/// The sound itself still plays as before.
@available(macOS 14.2, *)
private final class ProcessTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?

    /// `heard` runs on `queue` with a mono mix and its sample rate.
    init?(_ processes: [AudioObjectID], queue: DispatchQueue, heard: @escaping (UnsafeBufferPointer<Float>, Double) -> Void) {
        let description = CATapDescription(monoMixdownOfProcesses: processes)
        description.name = "Veylit music bars"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        guard Self.ok(AudioHardwareCreateProcessTap(description, &tap), "create tap") else { return nil }

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard Self.ok(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "read format"),
              format.mSampleRate > 0, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else { stop(); return nil }

        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Veylit music bars",
            kAudioAggregateDeviceUIDKey: "app.veylit.mac.levels.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]]
        ]
        guard Self.ok(AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device), "create device") else { stop(); return nil }

        let rate = format.mSampleRate
        let made = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, _, _ in
            let buffer = input.pointee.mBuffers
            guard input.pointee.mNumberBuffers > 0, let data = buffer.mData, buffer.mNumberChannels == 1 else { return }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            heard(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count), rate)
        }
        guard Self.ok(made, "create reader"), Self.ok(AudioDeviceStart(device, proc), "start") else { stop(); return nil }
    }

    func stop() {
        if device != kAudioObjectUnknown {
            if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; device = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop() }

    private static func ok(_ status: OSStatus, _ step: String) -> Bool {
        if status != noErr { MusicLevels.log.error("Couldn't \(step, privacy: .public): \(status)") }
        return status == noErr
    }
}

// MARK: - What the bars read

final class MusicLevels: @unchecked Sendable {
    static let shared = MusicLevels()
    static let bands = 6
    static let log = Logger(subsystem: "app.veylit.mac", category: "levels")
    static var supported: Bool { if #available(macOS 14.2, *) { return true } else { return false } }

    private struct Shared {
        var app = ""
        var levels = [Float](repeating: 0, count: MusicLevels.bands)
        var heard = false                    // real sound has arrived, so the permission is there
        var lastRead: CFTimeInterval = 0
        var lastBuffer: CFTimeInterval = 0
        var active = false                   // `control` is looking after a tap
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    // Making and removing taps can take a while, so it never happens on the main thread.
    private let control = DispatchQueue(label: "veylit.levels.control", qos: .userInitiated)
    private let io = DispatchQueue(label: "veylit.levels.io", qos: .userInteractive)
    // Only touched on `control`.
    private var tap: AnyObject?
    private var tapped: [AudioObjectID] = []
    private var tapStarted: CFTimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var listener: AudioObjectPropertyListenerBlock?

    /// Called once per frame by bars that are on screen. Asking is what keeps the tap alive.
    /// Returns nil until real sound has been heard.
    func read(app: String) -> [Float]? {
        let now = CACurrentMediaTime()
        let (levels, change) = shared.withLock { s -> ([Float]?, Bool) in
            s.lastRead = now
            let change = !s.active || s.app != app
            if s.app != app { s.app = app; s.heard = false }
            s.active = true
            return (s.heard ? s.levels : nil, change)
        }
        if change { control.async { self.begin() } }
        return levels
    }

    private func begin() {
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: control)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.check() }
            t.resume()
            timer = t
            // A browser starts its sound process late, and ends it when it likes.
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.retap() }
            var address = AudioProcesses.listAddress
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, block)
            listener = block
        }
        retap()
    }

    /// Points the tap at whichever processes make the app's sound now.
    private func retap(force: Bool = false) {
        guard #available(macOS 14.2, *), timer != nil else { return }
        let processes = AudioProcesses.of(shared.withLock { $0.app })
        guard force || processes != tapped else { return }
        (tap as? ProcessTap)?.stop()
        tap = nil; tapped = processes
        guard !processes.isEmpty else { return }
        var analyzer: BandAnalyzer?
        let shared = self.shared
        tapStarted = CACurrentMediaTime()
        tap = ProcessTap(processes, queue: io) { samples, rate in
            if analyzer == nil { analyzer = BandAnalyzer(bands: MusicLevels.bands, sampleRate: rate) }
            analyzer!.add(samples)
            let levels = analyzer!.levels, sound = vDSP.maximumMagnitude(samples) > 1e-5, now = CACurrentMediaTime()
            shared.withLock { s in
                s.levels = levels; s.lastBuffer = now
                if sound { s.heard = true }
            }
        }
        Self.log.info("Listening to \(processes.count) process(es): \(self.tap != nil, privacy: .public)")
    }

    private func check() {
        let now = CACurrentMediaTime()
        let (idle, lastBuffer) = shared.withLock { s -> (Bool, CFTimeInterval) in
            let idle = now - s.lastRead > 2
            if idle { s.active = false; s.heard = false; s.levels = [Float](repeating: 0, count: MusicLevels.bands) }
            return (idle, s.lastBuffer)
        }
        if idle { end() }
        // Buffers can stop for good when the output device changes. Start over.
        else if tap != nil, now - max(lastBuffer, tapStarted) > 3 { retap(force: true) }
    }

    private func end() {
        timer?.cancel(); timer = nil
        if let listener {
            var address = AudioProcesses.listAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        }
        listener = nil
        if #available(macOS 14.2, *) { (tap as? ProcessTap)?.stop() }
        tap = nil; tapped = []
        Self.log.info("Stopped listening")
    }
}
