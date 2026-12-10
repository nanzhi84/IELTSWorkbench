import AppKit
import AVFoundation
import CoreServices
import Foundation
import IELTSData
import SwiftUI

// MARK: - macOS Local System Dictionary Phonetics (CoreServices)

@MainActor
final class LocalDictionaryPhonetics {
    static let shared = LocalDictionaryPhonetics()

    private struct CacheKey: Hashable, Sendable {
        let term: String
        let accent: ClipSpeechAccent
    }

    private static let edgeTrim = CharacterSet(charactersIn: "\"'“”‘’()[].,;:")
    private static let lookupQueue = DispatchQueue(label: "ielts.workbench.clips.dictionary-phonetics", qos: .utility)
    private let cache = BoundedClipCache<CacheKey, PhoneticFormatter.ParsedPronunciation?>(maxEntries: 128)
    private var inFlightTasks: [CacheKey: Task<PhoneticFormatter.ParsedPronunciation?, Never>] = [:]
    private init() {}

    static func lookupKey(for term: String, accent: ClipSpeechAccent) -> String {
        let cleaned = ClipsHelpers.trimmed(term)
        return cleaned.isEmpty ? "" : "\(cleaned.lowercased())|\(accent.rawValue)"
    }

    func cachedOrResolved(
        for term: String, accent: ClipSpeechAccent, resolvedKey: String, resolved: PhoneticFormatter.ParsedPronunciation?
    ) -> PhoneticFormatter.ParsedPronunciation? {
        let key = Self.lookupKey(for: term, accent: accent)
        if !key.isEmpty && resolvedKey == key { return resolved }
        guard let cleaned = Self.normalizeLookupTerm(term) else { return nil }
        return cache.get(CacheKey(term: cleaned.lowercased(), accent: accent)) ?? nil
    }

    func resolvePronunciation(for term: String, preferredAccent: ClipSpeechAccent) async -> PhoneticFormatter.ParsedPronunciation? {
        guard let cleaned = Self.normalizeLookupTerm(term) else { return nil }
        let key = CacheKey(term: cleaned.lowercased(), accent: preferredAccent)
        if let hit = cache.get(key) { return hit }
        if let existing = inFlightTasks[key] { return await existing.value }

        let task = Task<PhoneticFormatter.ParsedPronunciation?, Never> {
            await withCheckedContinuation { continuation in
                Self.lookupQueue.async {
                    let cf = cleaned as CFString
                    let def = DCSCopyTextDefinition(nil, cf, CFRangeMake(0, CFStringGetLength(cf)))?
                        .takeRetainedValue() as String?
                    continuation.resume(returning: def.flatMap {
                        PhoneticFormatter.extractStandardIPA(fromDefinition: $0, queriedTerm: cleaned, preferredAccent: preferredAccent)
                    })
                }
            }
        }
        inFlightTasks[key] = task
        let resolved = await task.value
        if inFlightTasks[key] == task { inFlightTasks.removeValue(forKey: key) }
        cache.set(resolved, for: key)
        return resolved
    }

    private static func normalizeLookupTerm(_ term: String) -> String? {
        let cleaned = ClipsHelpers.trimmed(ClipsHelpers.trimmed(term).trimmingCharacters(in: edgeTrim))
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return nil }
        let words = cleaned.split(whereSeparator: \.isWhitespace).count
        let hasLatin = cleaned.unicodeScalars.contains { (65...90).contains($0.value) || (97...122).contains($0.value) }
        return ((1...3).contains(words) && hasLatin) ? cleaned : nil
    }
}

// MARK: - macOS Local Speech Pronunciation Player (AVFoundation, Serialized & Leak-Safe)

@MainActor
final class ClipSpeechPlayer: NSObject, ObservableObject {
    private static let accentDefaultsKey = "ielts.workbench.clips.speechAccent"
    private static var cachedVoicesByAccent: [ClipSpeechAccent: AVSpeechSynthesisVoice]?
    private static var voicePreloadTask: Task<Void, Never>?

    @Published var accent: ClipSpeechAccent {
        didSet { if oldValue != accent { UserDefaults.standard.set(accent.rawValue, forKey: Self.accentDefaultsKey) } }
    }
    @Published private(set) var activePlaybackKey: String?

    private var synthesizer: AVSpeechSynthesizer?
    private var activeUtteranceID: ObjectIdentifier?
    private var playbackGeneration: UInt64 = 0
    private var pendingSpeakTask: Task<Void, Never>?
    private var isTornDown = false

    override init() {
        self.accent = ClipSpeechAccent(rawValue: UserDefaults.standard.string(forKey: Self.accentDefaultsKey) ?? "") ?? .british
        super.init()
    }

    deinit {
        pendingSpeakTask?.cancel()
        guard let synth = synthesizer else { return }
        synth.delegate = nil
        let stopSynth = { (s: AVSpeechSynthesizer) in
            s.delegate = nil
            if s.isSpeaking || s.isPaused { s.stopSpeaking(at: .immediate) }
        }
        if Thread.isMainThread { stopSynth(synth) }
        else {
            let boxed = ClipUncheckedSendableBox(value: synth)
            DispatchQueue.main.async { stopSynth(boxed.value) }
        }
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        let synth = synthesizer ?? AVSpeechSynthesizer()
        if synth.delegate == nil { synth.delegate = self }
        synthesizer = synth
        return synth
    }

    func isPlaying(key: String) -> Bool { activePlaybackKey == key }

    func play(key: String, text: String, isSentence: Bool, toggleIfActive: Bool = false) {
        let trimmed = ClipsHelpers.trimmed(text)
        guard !trimmed.isEmpty else { return }
        if toggleIfActive && activePlaybackKey == key {
            stop()
            return
        }
        let cleaned = trimmed.count > 1200 ? String(trimmed.prefix(1200)) : trimmed
        isTornDown = false
        let synth = ensureSynthesizer()
        if Self.cachedVoicesByAccent == nil && Self.voicePreloadTask == nil {
            Self.voicePreloadTask = Task {
                let ids = await Task.detached(priority: .utility) { Self.resolveBestVoiceIdentifiers() }.value
                Self.cachedVoicesByAccent = ids.compactMapValues(AVSpeechSynthesisVoice.init(identifier:))
                Self.voicePreloadTask = nil
            }
        }
        pendingSpeakTask?.cancel()
        pendingSpeakTask = nil
        playbackGeneration &+= 1
        let gen = playbackGeneration
        let wasSpeaking = synth.isSpeaking || synth.isPaused
        activeUtteranceID = nil
        if wasSpeaking { synth.stopSpeaking(at: .immediate) }
        if activePlaybackKey != key { activePlaybackKey = key }

        if wasSpeaking {
            pendingSpeakTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 25_000_000)
                guard !Task.isCancelled, let self, !self.isTornDown, self.playbackGeneration == gen else { return }
                self.pendingSpeakTask = nil
                self.speakPrepared(text: cleaned, isSentence: isSentence, generation: gen)
            }
        } else {
            speakPrepared(text: cleaned, isSentence: isSentence, generation: gen)
        }
    }

    func stop() {
        pendingSpeakTask?.cancel()
        pendingSpeakTask = nil
        playbackGeneration &+= 1
        activeUtteranceID = nil
        if activePlaybackKey != nil { activePlaybackKey = nil }
        if let synth = synthesizer, synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
    }

    func teardown() {
        isTornDown = true
        stop()
        synthesizer?.delegate = nil
        synthesizer = nil
    }

    private func speakPrepared(text: String, isSentence: Bool, generation: UInt64) {
        guard !isTornDown, playbackGeneration == generation else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.cachedVoicesByAccent?[accent] ?? AVSpeechSynthesisVoice(language: accent.rawValue)
            ?? AVSpeechSynthesisVoice(language: "en-GB") ?? AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * (isSentence ? 0.96 : 0.90)
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.0
        activeUtteranceID = ObjectIdentifier(utterance)
        ensureSynthesizer().speak(utterance)
    }

    private nonisolated static func resolveBestVoiceIdentifiers() -> [ClipSpeechAccent: String] {
        let allVoices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.identifier.localizedCaseInsensitiveContains("eloquence")
                && !$0.identifier.localizedCaseInsensitiveContains("speech.synthesis.voice")
        }
        let langOrder: [ClipSpeechAccent: [String]] = [
            .british: ["en-GB", "en-AU", "en-US"], .american: ["en-US", "en-GB"], .australian: ["en-AU", "en-GB", "en-US"],
        ]
        var resolved: [ClipSpeechAccent: String] = [:]
        for accent in ClipSpeechAccent.allCases {
            for lang in langOrder[accent] ?? [] {
                if let best = allVoices.filter({ $0.language.caseInsensitiveCompare(lang) == .orderedSame })
                    .sorted(by: voicePreferenceOrder).first
                {
                    resolved[accent] = best.identifier
                    break
                }
            }
        }
        return resolved
    }

    private nonisolated static func voicePreferenceOrder(_ lhs: AVSpeechSynthesisVoice, _ rhs: AVSpeechSynthesisVoice) -> Bool {
        if lhs.quality.rawValue != rhs.quality.rawValue { return lhs.quality.rawValue > rhs.quality.rawValue }
        func rank(_ id: String) -> Int {
            let l = id.lowercased()
            if l.contains("premium") { return 4 }
            if l.contains("natural") { return 3 }
            if l.contains("enhanced") { return 2 }
            return (l.contains("compact") && !l.contains("super-compact")) ? 1 : 0
        }
        let lr = rank(lhs.identifier)
        let rr = rank(rhs.identifier)
        return lr != rr ? lr > rr : lhs.name < rhs.name
    }

    fileprivate func handleUtteranceEnded(_ utteranceID: ObjectIdentifier, generation: UInt64) {
        guard !isTornDown, playbackGeneration == generation, activeUtteranceID == utteranceID else { return }
        activeUtteranceID = nil
        if activePlaybackKey != nil { activePlaybackKey = nil }
    }
}

extension ClipSpeechPlayer: AVSpeechSynthesizerDelegate {
    private nonisolated func dispatchEnd(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.handleUtteranceEnded(id, generation: self?.playbackGeneration ?? 0) }
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { dispatchEnd(utterance) }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { dispatchEnd(utterance) }
}

@MainActor
enum ClipsOverlayHelpers {
    static func dismissTransientOverlays(speechPlayer: ClipSpeechPlayer? = nil) {
        speechPlayer?.stop()
        LocalDictionaryPopoverPresenter.shared.dismiss()
        DesktopMenuManager.shared.closeActiveMenu(animated: false)
    }
    static func clearFirstResponder() { NSApp.keyWindow?.makeFirstResponder(nil) }
}
