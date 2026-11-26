// TRACKpad: a menu bar widget that plays songs through the MacBook's Force Touch trackpad motor.
//
// The trackpad has no speaker. Like os6/nospeaker (github.com/os6/nospeaker, MIT), this drives the haptic
// motor through MultitouchSupport (a private macOS framework) fast enough that the glass itself makes the note.
//
// Songs: one built in (Mary Had a Little Lamb), plus any .txt file in ~/TrackpadSongs/songs. Song file format:
//
//   title: Mary Had a Little Lamb
//   bpm: 110
//   E6 D6 C6 D6 E6 E6 E6:2      <- notes; ":2" means 2 beats (default 1), "R" is a rest, " #" starts a comment, F#6 is a sharp
//
// Run with --play <song title or file> to play once from the terminal without the menu bar.

import AppKit
import SwiftUI
import Darwin
import Foundation

// MARK: - The haptic motor (MultitouchSupport, resolved at run time)

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

enum MotorError: Error, CustomStringConvertible {
    case missingAPI, noTrackpad, noHaptics
    var description: String {
        switch self {
        case .missingAPI: return "This macOS version doesn't have the trackpad functions this needs."
        case .noTrackpad: return "No trackpad was found."
        case .noHaptics: return "Found a trackpad, but it has no Force Touch motor."
        }
    }
}

final class Motor {
    private var ref: CFTypeRef?
    private var pointer: UnsafeMutableRawPointer?
    private var devices: CFArray?

    func open() throws {
        if pointer != nil { return }
        guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil
        else { throw MotorError.missingAPI }
        guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { throw MotorError.noTrackpad }
        devices = list
        var ids: [(id: UInt64, builtIn: Bool)] = []
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
        }
        for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
            if let r = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(r) == 0 {
                ref = r
                pointer = Unmanaged.passUnretained(r as AnyObject).toOpaque()
                return
            }
        }
        throw MotorError.noHaptics
    }

    func close() {
        if let ref { _ = actuatorClose?(ref) }
        ref = nil; pointer = nil
    }

    /// One sine tone at `hz` for `ms`, strength 0…1 (never past the motor's normal maximum).
    func tone(_ hz: Double, ms: Double, level: Float) {
        guard let pointer else { return }
        let shape: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
            "Tones": [["Type": "Sine", "Amplitude": 1.0, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": hz / 1000]],
        ]
        guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
        _ = actuationPlay!(act, pointer, 0, min(1, max(0, level)), 0)
        Unmanaged<AnyObject>.fromOpaque(act).release()
    }
}

// MARK: - Clock

var timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)

/// Sleeps until a moment on the clock, spinning only for the last ~1.5 ms to keep timing tight.
func waitUntil(_ t: UInt64, stop: () -> Bool) {
    let margin = UInt64(0.0015 * ticksPerSecond)
    while !stop() {
        let n = mach_absolute_time()
        if n >= t { return }
        if t - n > margin { usleep(useconds_t(Double(t - n - margin) / ticksPerSecond * 1e6)) }
    }
}

// MARK: - Songs

struct Note { let hz: Double?; let beats: Double }   // hz nil = rest
struct Song: Identifiable {
    let title: String; let bpm: Double; let notes: [Note]
    var file: URL? = nil                       // nil for the built-in song
    var id: String { title }
    var beats: Double { notes.reduce(0) { $0 + $1.beats } }
}

func hz(_ name: String) -> Double? {
    let names: [String: Int] = ["C": -9, "C#": -8, "Db": -8, "D": -7, "D#": -6, "Eb": -6, "E": -5, "F": -4, "F#": -3,
                                "Gb": -3, "G": -2, "G#": -1, "Ab": -1, "A": 0, "A#": 1, "Bb": 1, "B": 2]
    guard let last = name.last, let octave = Int(String(last)), let semi = names[String(name.dropLast())] else { return nil }
    return 440 * pow(2, Double(semi + (octave - 4) * 12) / 12)
}

/// Drops a "# comment". A "#" only starts a comment at the start of a line or after a space, so sharps (F#6) survive.
func stripComment(_ line: String) -> String {
    var previous: Character = " "
    for (i, ch) in line.enumerated() {
        if ch == "#" && previous.isWhitespace { return String(line.prefix(i)) }
        previous = ch
    }
    return line
}

func parseSong(_ text: String, fallbackTitle: String) -> Song? {
    var title = fallbackTitle, bpm = 110.0
    var notes: [Note] = []
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = stripComment(String(rawLine))
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("title:") { title = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces); continue }
        if trimmed.lowercased().hasPrefix("bpm:") { bpm = Double(trimmed.dropFirst(4).trimmingCharacters(in: .whitespaces)) ?? bpm; continue }
        for token in trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," || $0 == "|" }) {
            let parts = token.split(separator: ":")
            let name = String(parts[0])
            let beats = parts.count > 1 ? Double(parts[1]) ?? 1 : 1
            if name.uppercased() == "R" { notes.append(Note(hz: nil, beats: beats)) }
            else if let f = hz(name) { notes.append(Note(hz: f, beats: beats)) }
        }
    }
    return notes.isEmpty ? nil : Song(title: title, bpm: bpm, notes: notes)
}

// Octave 6 (about 1–1.6 kHz) is where the trackpad is loudest and cleanest.
let marySource = """
title: Mary Had a Little Lamb
bpm: 112
E6 D6 C6 D6  E6 E6 E6:2     # Ma-ry had a lit-tle lamb
D6 D6 D6:2   E6 G6 G6:2     # lit-tle lamb, lit-tle lamb
E6 D6 C6 D6  E6 E6 E6 E6    # Ma-ry had a lit-tle lamb, its
D6 D6 E6 D6  C6:4           # fleece was white as snow
"""

let songsFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("TrackpadSongs/songs")

func loadSongs() -> [Song] {
    var songs: [Song] = []
    let hidden = Set(UserDefaults.standard.stringArray(forKey: "hiddenSongs") ?? [])
    if let mary = parseSong(marySource, fallbackTitle: "Mary Had a Little Lamb"), !hidden.contains(mary.title) { songs.append(mary) }
    let files = (try? FileManager.default.contentsOfDirectory(at: songsFolder, includingPropertiesForKeys: nil)) ?? []
    for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension.lowercased() == "txt" {
        if let text = try? String(contentsOf: url, encoding: .utf8),
           var song = parseSong(text, fallbackTitle: url.deletingPathExtension().lastPathComponent),
           !songs.contains(where: { $0.title == song.title }) {
            song.file = url
            songs.append(song)
        }
    }
    return songs
}

// MARK: - Player

func nowSeconds() -> Double { Double(mach_absolute_time()) / ticksPerSecond }

final class Player {
    let motor = Motor()
    private let lock = NSLock()
    private var current = 0
    private let queue = DispatchQueue(label: "trackpad-songs.player", qos: .userInteractive)

    // Speed and volume are read while the song plays, so changing them takes effect at once and the song carries on
    // from where it was. Both are saved between launches.
    private var _speed: Double = UserDefaults.standard.object(forKey: "speed") as? Double ?? 1.0
    private var _volume: Double = UserDefaults.standard.object(forKey: "volume") as? Double ?? 0.6
    var speed: Double {
        get { lock.lock(); defer { lock.unlock() }; return _speed }
        set { lock.lock(); _speed = newValue; lock.unlock(); UserDefaults.standard.set(newValue, forKey: "speed") }
    }
    var volume: Double {
        get { lock.lock(); defer { lock.unlock() }; return _volume }
        set { lock.lock(); _volume = newValue; lock.unlock(); UserDefaults.standard.set(newValue, forKey: "volume") }
    }

    // Where the song is, for the menu: position and length in beats, and the beats per second right now.
    private var _position = 0.0, _total = 0.0, _bpm = 100.0
    private var _pendingSeek: Double?
    private var _paused = false
    /// Pausing holds the song where it is; un-pausing carries on from that spot.
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }
    func status() -> (position: Double, total: Double, rate: Double) {
        lock.lock(); defer { lock.unlock() }
        return (_position, _total, _bpm * _speed / 60)
    }
    /// Jumps to a place in the song, 0 (start) to 1 (end).
    func seek(toFraction f: Double) { lock.lock(); _pendingSeek = max(0, min(1, f)) * _total; lock.unlock() }
    /// Jumps forward or back by some seconds at the current speed.
    func seek(bySeconds s: Double) {
        lock.lock(); _pendingSeek = _position + s * _bpm * _speed / 60; lock.unlock()
    }

    /// Every play gets a ticket; stopping or starting another song moves the current ticket on, which
    /// ends any older play within a few milliseconds.
    func cancelled(_ ticket: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return ticket != current }
    @discardableResult func newTicket() -> Int { lock.lock(); defer { lock.unlock() }; current += 1; return current }
    func stop() { newTicket() }
    /// Stops whatever is playing and plays `song` on a background queue. Songs never overlap: the
    /// new one starts as soon as the old one has let go of the motor.
    func start(_ song: Song, finished: @escaping (_ ticket: Int, _ error: Error?) -> Void) -> Int {
        let ticket = newTicket()
        paused = false
        queue.async {
            guard !self.cancelled(ticket) else { return }   // a newer song was picked while this one waited
            var failure: Error?
            do { try self.play(song, ticket: ticket) } catch { failure = error }
            finished(ticket, failure)
        }
        return ticket
    }

    /// Plays the song on the calling thread. Time is kept in beats and mapped to the clock through the current
    /// speed, so a speed change or a jump just moves the anchor. Each note is a run of short tones of whole periods,
    /// with a soft attack, a short glide from the previous note, a touch of vibrato on long notes, and a small gap
    /// between notes so repeated notes (E E E) are heard separately.
    func play(_ song: Song, ticket: Int? = nil) throws {
        try motor.open()
        let ticket = ticket ?? newTicket()
        let stopRequested = { self.cancelled(ticket) }

        var starts: [Double] = []
        var total = 0.0
        for n in song.notes { starts.append(total); total += n.beats }
        lock.lock(); _position = 0; _total = total; _bpm = song.bpm; _pendingSeek = nil; lock.unlock()

        var rate = song.bpm * speed / 60          // beats per second
        var anchorBeat = 0.0, anchorTime = nowSeconds()
        func beatNow() -> Double { anchorBeat + (nowSeconds() - anchorTime) * rate }
        var idx = 0
        var previous: Double?
        var deadline = nowSeconds()
        var pausedAt: Double?                     // beat where a pause began

        while idx < song.notes.count && !stopRequested() {
            lock.lock(); let seek = _pendingSeek; _pendingSeek = nil; let isPaused = _paused; lock.unlock()
            let newRate = song.bpm * speed / 60
            if let seek {
                let b = max(0, min(seek, total))
                idx = starts.lastIndex(where: { $0 <= b }) ?? 0; previous = nil
                if pausedAt != nil { pausedAt = b } else { anchorBeat = b; anchorTime = nowSeconds() }
                rate = newRate
            } else if newRate != rate {
                if pausedAt == nil { anchorBeat = beatNow(); anchorTime = nowSeconds() }
                rate = newRate
            }
            if isPaused {
                if pausedAt == nil { pausedAt = beatNow() }
                lock.lock(); _position = min(pausedAt!, total); lock.unlock()
                usleep(10_000)
                continue
            }
            if let pb = pausedAt { anchorBeat = pb; anchorTime = nowSeconds(); pausedAt = nil; previous = nil }
            let b = beatNow()
            lock.lock(); _position = min(b, total); lock.unlock()

            let note = song.notes[idx]
            let s = starts[idx], e = s + note.beats
            if b >= e { previous = note.hz; idx += 1; continue }
            guard let target = note.hz else { usleep(useconds_t(min(0.01, max(0.001, (e - b) / rate)) * 1e6)); continue }

            let length = note.beats / rate
            let soundEnd = e - min(0.07, length * 0.18) * rate          // each note ends a hair early
            if b >= soundEnd { usleep(useconds_t(min(0.01, max(0.001, (e - b) / rate)) * 1e6)); continue }

            let age = (b - s) / rate
            var f = target
            if let from = previous, from != target, age < 0.035 { f = from * pow(target / from, age / 0.035) }
            if age > 0.25 { f *= pow(2, min(1, (age - 0.25) / 0.3) * 0.18 * sin(2 * .pi * 5.6 * age) / 12) }
            var level = age < 0.012 ? 0.55 + 0.45 * age / 0.012 : 1.0
            if idx == song.notes.count - 1 { level *= max(0.15, 1 - age / max(0.05, (soundEnd - s) / rate)) }
            let seg = max(1, ((age < 0.05 ? 0.02 : 0.045) * f).rounded()) / f
            let remaining = (soundEnd - b) / rate
            let t0 = nowSeconds()
            if deadline < t0 - 0.002 { deadline = t0 }
            motor.tone(f, ms: min(seg, remaining + 0.004) * 1000, level: Float(level * volume))
            deadline += seg
            waitUntil(UInt64(deadline * ticksPerSecond), stop: stopRequested)
        }
        lock.lock(); _position = _total; lock.unlock()
    }
}

// MARK: - MIDI import

struct MidiNote { var start: Int; var end: Int; var pitch: Int }
struct MidiError: Error, CustomStringConvertible { let description: String }

struct ImportedSong { let text: String; let noteCount: Int; let seconds: Double }

/// Reads a standard MIDI file and turns its melody into the song text format.
/// Melody = the track with the highest average pitch among the busier tracks (drums skipped); where notes overlap,
/// the highest one wins. The whole tune is moved by octaves into the range the trackpad plays loudest.
func importMIDI(_ data: Data, startBar: Int) throws -> ImportedSong {
    let b = [UInt8](data)
    var i = 0
    func u16() throws -> Int { guard i + 2 <= b.count else { throw MidiError(description: "The file ends too early.") }; defer { i += 2 }; return Int(b[i]) << 8 | Int(b[i + 1]) }
    func u32() throws -> Int { guard i + 4 <= b.count else { throw MidiError(description: "The file ends too early.") }; defer { i += 4 }; return b[i..<i + 4].reduce(0) { $0 << 8 | Int($1) } }
    guard b.count > 14, Array(b[0..<4]) == Array("MThd".utf8) else { throw MidiError(description: "That isn't a MIDI file.") }
    i = 4
    let headerLength = try u32()
    _ = try u16()                       // format
    let trackCount = try u16()
    let division = try u16()
    if division & 0x8000 != 0 { throw MidiError(description: "This MIDI file uses timecode timing, which isn't supported.") }
    let ppq = max(1, division)
    i = 8 + headerLength

    var groups: [[MidiNote]] = []
    var microsPerBeat: Double?
    var beatsPerBar = 4.0
    var sawTimeSig = false

    for _ in 0..<trackCount {
        guard i + 8 <= b.count else { break }
        let isTrack = Array(b[i..<i + 4]) == Array("MTrk".utf8)
        i += 4
        let length = try u32()
        let end = min(b.count, i + length)
        guard isTrack else { i = end; continue }
        var tick = 0
        var running: UInt8 = 0
        var active: [Int: Int] = [:]                  // channel*128+pitch -> start tick
        var byChannel: [Int: [MidiNote]] = [:]
        func vlq() -> Int { var v = 0; while i < end { let c = b[i]; i += 1; v = v << 7 | Int(c & 0x7F); if c & 0x80 == 0 { break } }; return v }
        while i < end {
            tick += vlq()
            guard i < end else { break }
            var status = b[i]
            if status & 0x80 != 0 { i += 1; if status < 0xF0 { running = status } } else { status = running }
            if status == 0xFF {
                guard i < end else { break }
                let type = b[i]; i += 1
                let len = vlq()
                if type == 0x51, len == 3, i + 3 <= end, microsPerBeat == nil {
                    microsPerBeat = Double(Int(b[i]) << 16 | Int(b[i + 1]) << 8 | Int(b[i + 2]))
                } else if type == 0x58, len >= 2, i + 2 <= end, !sawTimeSig {
                    sawTimeSig = true
                    beatsPerBar = Double(b[i]) * 4 / pow(2, Double(b[i + 1]))
                }
                i += len
            } else if status == 0xF0 || status == 0xF7 {
                i += vlq()
            } else {
                let kind = status & 0xF0, channel = Int(status & 0x0F)
                let dataBytes = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                guard i + dataBytes <= end else { break }
                let d1 = Int(b[i]), d2 = dataBytes == 2 ? Int(b[i + 1]) : 0
                i += dataBytes
                guard channel != 9 else { continue }   // drums
                let key = channel * 128 + d1
                if kind == 0x90 && d2 > 0 {
                    if active[key] == nil { active[key] = tick }
                } else if kind == 0x80 || (kind == 0x90 && d2 == 0) {
                    if let st = active.removeValue(forKey: key) { byChannel[channel, default: []].append(MidiNote(start: st, end: max(tick, st + 1), pitch: d1)) }
                }
            }
        }
        for (key, st) in active { byChannel[key / 128, default: []].append(MidiNote(start: st, end: max(tick, st + 1), pitch: key % 128)) }
        for (_, notes) in byChannel where notes.count >= 8 { groups.append(notes) }
        i = end
    }
    guard !groups.isEmpty else { throw MidiError(description: "No melody notes were found in that file.") }

    // Melody track: highest average pitch among the busier tracks.
    let busiest = groups.map { $0.count }.max()!
    let candidates = groups.filter { Double($0.count) >= Double(busiest) * 0.4 }
    func mean(_ n: [MidiNote]) -> Double { Double(n.reduce(0) { $0 + $1.pitch }) / Double(n.count) }
    var notes = candidates.max { mean($0) < mean($1) }!

    // Start at the chosen bar.
    let startTick = Int((Double(max(1, startBar) - 1) * beatsPerBar * Double(ppq)).rounded())
    notes = notes.compactMap { n in
        if n.end <= startTick { return nil }
        var m = n; m.start = max(0, n.start - startTick); m.end = n.end - startTick
        return m
    }
    guard !notes.isEmpty else { throw MidiError(description: "There are no notes at or after bar \(startBar).") }

    // One note at a time: highest wins, and a note ends where the next begins.
    notes.sort { $0.start != $1.start ? $0.start < $1.start : $0.pitch > $1.pitch }
    var mono: [MidiNote] = []
    for n in notes {
        if var last = mono.last {
            if n.start == last.start { continue }
            if last.end > n.start { last.end = n.start; mono[mono.count - 1] = last }
        }
        mono.append(n)
    }

    // Move by whole octaves so the middle of the tune sits near C6, then fold strays into 98 Hz–3951 Hz.
    let pitches = mono.map { $0.pitch }.sorted()
    let median = Double(pitches[pitches.count / 2])
    let shift = 12 * Int(((84 - median) / 12).rounded())
    func fold(_ p: Int) -> Int { var q = p + shift; while q > 107 { q -= 12 }; while q < 43 { q += 12 }; return q }
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    func name(_ p: Int) -> String { "\(names[p % 12])\(p / 12 - 1)" }
    func beats(_ sixteenths: Int) -> String { String(format: "%g", Double(sixteenths) / 4) }

    var tokens: [String] = []
    var cursor = 0, count = 0
    for n in mono {
        let st = Int((Double(n.start) / Double(ppq) * 4).rounded())
        let en = max(st + 1, Int((Double(n.end) / Double(ppq) * 4).rounded()))
        let from = max(st, cursor)
        if en <= from { continue }
        if from > cursor { tokens.append("R:" + beats(from - cursor)) }
        tokens.append("\(name(fold(n.pitch))):" + beats(en - from))
        cursor = en; count += 1
    }
    let bpm = (60_000_000 / (microsPerBeat ?? 500_000)).rounded()
    var lines: [String] = []
    var k = 0
    while k < tokens.count { lines.append(tokens[k..<min(k + 12, tokens.count)].joined(separator: " ")); k += 12 }
    return ImportedSong(text: "bpm: \(Int(bpm))\n# Imported from a MIDI file. Melody only, moved \(shift / 12) octave(s).\n" + lines.joined(separator: "\n") + "\n",
                        noteCount: count, seconds: Double(cursor) / 4 * 60 / bpm)
}

// MARK: - Panel (looks like a macOS widget)

func clockText(_ seconds: Double) -> String {
    let t = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", t / 60, t % 60)
}

/// Everything the panel shows. Speed and volume go straight to the player, so they change a song mid-play.
final class AppModel: ObservableObject {
    let player = Player()
    @Published var songs: [Song] = []
    @Published var nowPlaying: String?
    @Published var position = 0.0
    @Published var total = 0.0
    @Published var rate = 1.0
    @Published var scrubbing: Double?             // set while the position bar is being dragged
    @Published var paused = false
    @Published var lastPlayed: String?
    @Published var speed: Double { didSet { player.speed = speed } }
    @Published var volume: Double { didSet { player.volume = volume } }
    var currentTicket = 0
    var onPlayingChanged: ((Bool) -> Void)?
    var onImport: (() -> Void)?

    init() { speed = player.speed; volume = player.volume }

    func reload() { songs = loadSongs() }

    func tick() {
        let st = player.status()
        position = st.position; total = st.total; rate = max(0.0001, st.rate)
    }

    func play(_ song: Song) {
        nowPlaying = song.title
        lastPlayed = song.title
        paused = false
        onPlayingChanged?(true)
        currentTicket = player.start(song) { [weak self] ticket, error in
            DispatchQueue.main.async {
                guard let self, ticket == self.currentTicket else { return }   // an older song finishing
                self.nowPlaying = nil
                self.onPlayingChanged?(false)
                if let error {
                    let alert = NSAlert()
                    alert.messageText = "TRACKpad can't play on this Mac"
                    alert.informativeText = "\(error)\nIt needs a Force Touch trackpad (MacBook 2015 or later, or Magic Trackpad 2)."
                    alert.runModal()
                }
            }
        }
    }

    func stop() {
        player.stop()
        currentTicket = -1
        nowPlaying = nil
        paused = false
        onPlayingChanged?(false)
    }

    // Spotify-style transport.
    func togglePlayPause() {
        if nowPlaying == nil {
            if let song = songs.first(where: { $0.title == lastPlayed }) ?? songs.first { play(song) }
        } else {
            paused.toggle()
            player.paused = paused
            onPlayingChanged?(!paused)
        }
    }
    private func currentIndex() -> Int? { songs.firstIndex { $0.title == (nowPlaying ?? lastPlayed) } }
    func next() {
        guard !songs.isEmpty else { return }
        play(songs[((currentIndex() ?? -1) + 1) % songs.count])
    }
    /// Like most players: back to the start of the song if it's a few seconds in, otherwise the song before.
    func previous() {
        guard !songs.isEmpty else { return }
        if nowPlaying != nil, position / rate > 3 { player.seek(toFraction: 0); return }
        play(songs[((currentIndex() ?? 0) - 1 + songs.count) % songs.count])
    }

    /// Takes a song off the list. A song file goes to the Trash (so it can be put back); the built-in song is hidden.
    func remove(_ song: Song) {
        if song.title == nowPlaying { stop() }
        if let file = song.file {
            try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
        } else {
            var hidden = UserDefaults.standard.stringArray(forKey: "hiddenSongs") ?? []
            hidden.append(song.title)
            UserDefaults.standard.set(hidden, forKey: "hiddenSongs")
        }
        withAnimation(.easeOut(duration: 0.2)) { reload() }
    }

    func seconds(of song: Song) -> Double { song.beats * 60 / (song.bpm * max(0.1, speed)) }
}

/// Apple Music's red-pink, used everywhere the panel has colour.
enum Theme {
    static let accent = Color(red: 250 / 255, green: 45 / 255, blue: 72 / 255)      // #FA2D48
    static let accentLight = Color(red: 251 / 255, green: 92 / 255, blue: 116 / 255)  // #FB5C74
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

struct RoundIconButton: View {
    let symbol: String
    var size: CGFloat = 30
    var filled = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(filled ? Color.white : Color.primary)
                .frame(width: size, height: size)
                .background(Circle().fill(filled ? Theme.accent : Color.primary.opacity(hover ? 0.14 : 0.08)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct SettingRow: View {
    let symbol: String
    let label: String
    let readout: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(label).font(.system(size: 12)).frame(width: 46, alignment: .leading)
            if let step { Slider(value: $value, in: range, step: step).controlSize(.small) }
            else { Slider(value: $value, in: range).controlSize(.small) }
            Text(readout)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }
}

struct SongRow: View {
    let song: Song
    let playing: Bool
    let length: String
    let play: () -> Void
    let remove: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(playing ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.08)))
                Image(systemName: playing ? "waveform" : "music.note")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(playing ? Color.white : Color.secondary)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(song.title).font(.system(size: 12, weight: playing ? .semibold : .regular)).lineLimit(1)
                Text(length).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hover {
                Button(action: remove) {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 15))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove from list")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(hover ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: play)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .contextMenu {
            Button("Play", action: play)
            Button("Remove from List", role: .destructive, action: remove)
        }
    }
}

struct PanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            header
            nowPlayingCard
            settingsCard
            songsCard
        }
        .padding(12)
        .frame(width: 290)
        .tint(Theme.accent)
    }

    var header: some View {
        HStack {
            Text("TRACKpad").font(.system(size: 14, weight: .semibold))
            Spacer()
            Menu {
                Button("Stop") { model.stop() }.disabled(model.nowPlaying == nil)
                Divider()
                Button("Import MIDI…") { model.onImport?() }
                Button("Open Songs Folder") { NSWorkspace.shared.open(songsFolder) }
                Divider()
                Button("Quit TRACKpad") {
                    model.player.stop(); usleep(80_000); model.player.motor.close(); NSApp.terminate(nil)
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 13)).foregroundStyle(Theme.accent)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 4)
    }

    var nowPlayingCard: some View {
        let playing = model.nowPlaying != nil && model.total > 0
        let fraction = model.scrubbing ?? (playing ? min(1, model.position / model.total) : 0)
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(LinearGradient(colors: [Theme.accent, Theme.accentLight], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: playing && !model.paused ? "waveform" : "music.note")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(!playing ? "READY" : model.paused ? "PAUSED" : "NOW PLAYING")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.accent)
                        Text(model.nowPlaying ?? model.lastPlayed ?? "Pick a song below").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    }
                    Spacer()
                }
                Slider(value: Binding(get: { fraction }, set: { model.scrubbing = $0 }), in: 0...1) { editing in
                    if !editing, let f = model.scrubbing { model.player.seek(toFraction: f); model.scrubbing = nil }
                }
                .controlSize(.mini)
                .disabled(!playing)
                HStack {
                    Text(playing ? clockText(fraction * model.total / model.rate) : "0:00")
                        .frame(width: 34, alignment: .leading)
                    Spacer()
                    RoundIconButton(symbol: "backward.fill", size: 24) { model.previous() }
                    RoundIconButton(symbol: model.nowPlaying != nil && !model.paused ? "pause.fill" : "play.fill",
                                    size: 32, filled: true) { model.togglePlayPause() }
                        .padding(.horizontal, 6)
                    RoundIconButton(symbol: "forward.fill", size: 24) { model.next() }
                    Spacer()
                    Text(playing ? clockText(model.total / model.rate) : "0:00")
                        .frame(width: 34, alignment: .trailing)
                }
                .disabled(model.songs.isEmpty)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    var settingsCard: some View {
        Card {
            VStack(spacing: 8) {
                SettingRow(symbol: "hare", label: "Speed", readout: String(format: "%.2f×", model.speed),
                           value: $model.speed, range: 0.5...2.0, step: 0.05)
                SettingRow(symbol: "speaker.wave.2", label: "Volume", readout: "\(Int((model.volume * 100).rounded()))%",
                           value: $model.volume, range: 0.05...1.0)
            }
        }
    }

    var songsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "music.note").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                    Text("Songs").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("\(model.songs.count)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
                if model.songs.isEmpty {
                    Text("No songs yet. Import a MIDI file from the ••• menu.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.vertical, 8).padding(.horizontal, 4)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(model.songs) { song in
                                SongRow(song: song, playing: song.title == model.nowPlaying,
                                        length: clockText(model.seconds(of: song)),
                                        play: { model.play(song) }, remove: { model.remove(song) })
                            }
                        }
                    }
                    .frame(height: min(CGFloat(model.songs.count) * 38, 228))
                }
            }
        }
        .padding(.top, 0)
    }
}

// MARK: - Menu bar item

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let model = AppModel()
    var player: Player { model.player }
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    var host: NSHostingController<PanelView>!
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(at: songsFolder, withIntermediateDirectories: true)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        setIcon(playing: false)
        model.onPlayingChanged = { [weak self] playing in self?.setIcon(playing: playing) }
        model.onImport = { [weak self] in
            self?.popover.performClose(nil)
            DispatchQueue.main.async { self?.importMidiFile(); self?.model.reload() }
        }
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        host = NSHostingController(rootView: PanelView(model: model))
        host.sizingOptions = .preferredContentSize       // the panel is exactly as tall as what's in it
        popover.contentViewController = host
        model.reload()
    }

    func setIcon(playing: Bool) {
        let name = playing ? "waveform" : "music.note"
        if let image = NSImage(systemSymbolName: name, accessibilityDescription: "TRACKpad") {
            image.isTemplate = true
            statusItem.button?.image = image
            statusItem.button?.title = ""
        } else {
            statusItem.button?.title = playing ? "♫" : "♪"
        }
    }

    @objc func togglePanel() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = statusItem.button else { return }
        model.reload()
        model.tick()
        host.view.layoutSubtreeIfNeeded()
        popover.contentSize = host.view.fittingSize      // size it before showing, so it opens right under the icon
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.model.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func popoverDidClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    @objc func importMidiFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose a MIDI file"
        panel.allowedFileTypes = ["mid", "midi"]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let alert = NSAlert()
        alert.messageText = "Save as a trackpad song"
        alert.informativeText = "Give it a name. To start partway in, put the bar number you want to begin at."
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        nameField.placeholderString = "Song name"
        nameField.stringValue = url.deletingPathExtension().lastPathComponent
        let barField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        barField.placeholderString = "Start at bar (optional, default 1)"
        box.addSubview(nameField); box.addSubview(barField)
        alert.accessoryView = box
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let title = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let bar = Int(barField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 1
        let result = NSAlert()
        do {
            guard !title.isEmpty else { throw MidiError(description: "Please give the song a name.") }
            let imported = try importMIDI(try Data(contentsOf: url), startBar: bar)
            let safe = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            try? FileManager.default.createDirectory(at: songsFolder, withIntermediateDirectories: true)
            let file = songsFolder.appendingPathComponent(safe + ".txt")
            try ("title: \(title)\n" + imported.text).write(to: file, atomically: true, encoding: .utf8)
            result.messageText = "Saved \"\(title)\""
            result.informativeText = "\(imported.noteCount) notes, about \(Int(imported.seconds.rounded())) seconds. It's in the song list now."
        } catch {
            result.messageText = "Couldn't import that file"
            result.informativeText = "\(error)"
        }
        result.runModal()
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--play") {
    let wanted = i + 1 < args.count ? args[i + 1] : "Mary Had a Little Lamb"
    var song: Song?
    if FileManager.default.fileExists(atPath: wanted), let text = try? String(contentsOfFile: wanted, encoding: .utf8) {
        song = parseSong(text, fallbackTitle: (wanted as NSString).lastPathComponent)
    } else {
        song = loadSongs().first { $0.title.lowercased().contains(wanted.lowercased()) }
    }
    guard let song else { print("No song matching \"\(wanted)\"."); exit(1) }
    let player = Player()
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigint.setEventHandler { player.stop() }
    sigint.resume()
    print("Playing \(song.title) on the trackpad… (Ctrl-C to stop)")
    do { try player.play(song) } catch { print(error); exit(1) }
    player.motor.close()
    exit(0)
}

if let i = args.firstIndex(of: "--import"), i + 1 < args.count {   // prints the song a MIDI file would become
    let bar = i + 2 < args.count ? Int(args[i + 2]) ?? 1 : 1
    do {
        let song = try importMIDI(try Data(contentsOf: URL(fileURLWithPath: args[i + 1])), startBar: bar)
        print(song.text); print("# notes: \(song.noteCount), seconds: \(Int(song.seconds))")
    } catch { print("error: \(error)"); exit(1) }
    exit(0)
}

if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {   // renders the panel to a PNG, for checking the look
    MainActor.assumeIsolated {
        let model = AppModel(); model.reload()
        if args.contains("--dark") { NSApplication.shared.appearance = NSAppearance(named: .darkAqua) }
        let view = PanelView(model: model).background(Color(nsColor: .windowBackgroundColor))
        let renderer = ImageRenderer(content: view); renderer.scale = 2
        if let img = renderer.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
        }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
