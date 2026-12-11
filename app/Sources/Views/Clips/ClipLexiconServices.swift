import AppKit
import AVFoundation
import Combine
import CoreServices
import IELTSData
import SwiftUI

enum ClipPhoneticLookupState: Equatable, Sendable {
    case notApplicable
    case loading
    case resolved(String)
    case unavailable

    var ipaText: String? {
        if case .resolved(let ipa) = self { return ipa }
        return nil
    }
}

@MainActor
final class LocalDictionaryPhonetics {
    static let shared = LocalDictionaryPhonetics()

    enum CacheLookupResult {
        case hit(PhoneticFormatter.ParsedPronunciation?)
        case miss
    }

    private struct CacheKey: Hashable, Sendable {
        let term: String
        let accent: ClipSpeechAccent
    }

    private static let edgeTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’()[].,;:"))
    private static let lookupQueue = DispatchQueue(label: "ielts.workbench.clips.dictionary-phonetics", qos: .utility)
    private let cache = BoundedValueCache<CacheKey, PhoneticFormatter.ParsedPronunciation?>(countLimit: 128)
    private var inFlightTasks: [CacheKey: Task<PhoneticFormatter.ParsedPronunciation?, Never>] = [:]
    private init() {}

    static func canLookup(_ term: String) -> Bool {
        normalizeLookupTerm(term) != nil
    }

    static func lookupKey(for term: String, accent: ClipSpeechAccent) -> String {
        let cleaned = term.dsTrimmed
        return cleaned.isEmpty ? "" : "\(cleaned.lowercased())|\(accent.rawValue)"
    }

    func cachedLookup(for term: String, accent: ClipSpeechAccent) -> CacheLookupResult {
        guard let cleaned = Self.normalizeLookupTerm(term) else { return .hit(nil) }
        if let hit = cache.value(for: CacheKey(term: cleaned.lowercased(), accent: accent)) {
            return .hit(hit)
        }
        return .miss
    }

    func cachedOrResolved(
        for term: String, accent: ClipSpeechAccent, resolvedKey: String, resolved: PhoneticFormatter.ParsedPronunciation?
    ) -> PhoneticFormatter.ParsedPronunciation? {
        let key = Self.lookupKey(for: term, accent: accent)
        if !key.isEmpty && resolvedKey == key { return resolved }
        guard let cleaned = Self.normalizeLookupTerm(term) else { return nil }
        return cache.value(for: CacheKey(term: cleaned.lowercased(), accent: accent)) ?? nil
    }

    func resolvePronunciation(for term: String, preferredAccent: ClipSpeechAccent) async -> PhoneticFormatter.ParsedPronunciation? {
        guard let cleaned = Self.normalizeLookupTerm(term) else { return nil }
        let key = CacheKey(term: cleaned.lowercased(), accent: preferredAccent)
        if let hit = cache.value(for: key) { return hit }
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
        let cleaned = term.trimmingCharacters(in: edgeTrim)
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return nil }
        let words = cleaned.split(whereSeparator: \.isWhitespace).count
        let hasLatin = cleaned.unicodeScalars.contains { (65...90).contains($0.value) || (97...122).contains($0.value) }
        return ((1...3).contains(words) && hasLatin) ? cleaned : nil
    }
}

@MainActor
struct ClipResolvedPhonetic {
    var key = ""
    var pronunciation: PhoneticFormatter.ParsedPronunciation?
    var isLoaded = false

    func ipa(for term: String, accent: ClipSpeechAccent) -> String? {
        LocalDictionaryPhonetics.shared.cachedOrResolved(
            for: term, accent: accent, resolvedKey: key, resolved: pronunciation
        )?.ipa
    }

    func state(for term: String, accent: ClipSpeechAccent, isFullSentence: Bool) -> ClipPhoneticLookupState {
        guard !isFullSentence, LocalDictionaryPhonetics.canLookup(term) else { return .notApplicable }
        let targetKey = LocalDictionaryPhonetics.lookupKey(for: term, accent: accent)
        if !targetKey.isEmpty && key == targetKey && isLoaded {
            return pronunciation.map { .resolved($0.ipa) } ?? .unavailable
        }
        switch LocalDictionaryPhonetics.shared.cachedLookup(for: term, accent: accent) {
        case .hit(let parsed):
            return parsed.map { .resolved($0.ipa) } ?? .unavailable
        case .miss:
            return .loading
        }
    }

    static func load(term: String?, key: String, accent: ClipSpeechAccent) async -> Self? {
        guard !key.isEmpty, let term else { return Self() }
        let fetched = await LocalDictionaryPhonetics.shared.resolvePronunciation(for: term, preferredAccent: accent)
        return Task.isCancelled ? nil : Self(key: key, pronunciation: fetched, isLoaded: true)
    }
}

@MainActor
final class ClipSpeechPlayer: NSObject, ObservableObject {
    private static var cachedVoicesByAccent: [ClipSpeechAccent: AVSpeechSynthesisVoice]?
    private static var voicePreloadTask: Task<Void, Never>?
    private static var loggedMissingVoiceAccents: Set<ClipSpeechAccent> = []

    private let preferences: WorkbenchPreferencesStore
    private var accentCancellable: AnyCancellable?

    @Published var accent: ClipSpeechAccent {
        didSet {
            if oldValue != accent, preferences.speechAccent != accent {
                preferences.speechAccent = accent
            }
        }
    }
    @Published private(set) var activePlaybackKey: String?
    @Published private(set) var isVoiceAvailable = true
    var onUnavailable: ((String) -> Void)?

    private var synthesizer: AVSpeechSynthesizer?
    private var activeUtteranceID: ObjectIdentifier?
    private var playbackGeneration: UInt64 = 0
    private var pendingSpeakTask: Task<Void, Never>?
    private var isTornDown = false

    init(preferences: WorkbenchPreferencesStore? = nil) {
        let resolvedPreferences = preferences ?? .shared
        self.preferences = resolvedPreferences
        self.accent = resolvedPreferences.speechAccent
        super.init()
        self.accentCancellable = resolvedPreferences.$speechAccent
            .removeDuplicates()
            .sink { [weak self] next in
                guard let self, self.accent != next else { return }
                self.accent = next
            }
    }

    deinit {
        pendingSpeakTask?.cancel()
        guard let synth = synthesizer else { return }
        synth.delegate = nil
        let boxed = UncheckedSendableBox(synth)
        dsRunOnMain {
            boxed.value.delegate = nil
            if boxed.value.isSpeaking || boxed.value.isPaused { boxed.value.stopSpeaking(at: .immediate) }
        }
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        let synth = synthesizer ?? AVSpeechSynthesizer()
        if synth.delegate == nil { synth.delegate = self }
        synthesizer = synth
        return synth
    }

    func isPlaying(key: String) -> Bool { activePlaybackKey == key }
    func playBrowseTerm(clipId: Int64, text: String, isFullSentence: Bool) {
        play(key: "term:\(clipId)", text: text, isSentence: isFullSentence, toggleIfActive: true)
    }
    func playBrowseSentence(clipId: Int64, text: String) {
        play(key: "sentence:\(clipId)", text: text, isSentence: true, toggleIfActive: true)
    }

    private func resetPendingSpeech() -> UInt64 {
        pendingSpeakTask?.cancel()
        pendingSpeakTask = nil
        playbackGeneration &+= 1
        activeUtteranceID = nil
        return playbackGeneration
    }

    func play(key: String, text: String, isSentence: Bool, toggleIfActive: Bool = false) {
        let trimmed = text.dsTrimmed
        guard !trimmed.isEmpty, ClipsHelpers.hasSpeakableContent(trimmed) else {
            onUnavailable?("当前内容无可朗读英文文本")
            return
        }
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
        let gen = resetPendingSpeech()
        let wasSpeaking = synth.isSpeaking || synth.isPaused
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
        _ = resetPendingSpeech()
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
        let preferredVoice = Self.cachedVoicesByAccent?[accent] ?? AVSpeechSynthesisVoice(language: accent.rawValue)
        let resolvedVoice = preferredVoice ?? AVSpeechSynthesisVoice(language: "en-GB") ?? AVSpeechSynthesisVoice(language: "en-US")
        guard let voice = resolvedVoice else {
            if isVoiceAvailable { isVoiceAvailable = false }
            activeUtteranceID = nil
            if activePlaybackKey != nil { activePlaybackKey = nil }
            if Self.loggedMissingVoiceAccents.insert(accent).inserted {
                ObsLog.ui.warning("TTS voice unavailable for accent=\(self.accent.rawValue, privacy: .public)")
            }
            onUnavailable?("当前系统未安装英文语音包，请在系统设置中下载英文朗读语音")
            return
        }
        if !isVoiceAvailable { isVoiceAvailable = true }
        if preferredVoice == nil, Self.loggedMissingVoiceAccents.insert(accent).inserted {
            ObsLog.ui.warning(
                "TTS voice missing for accent=\(self.accent.rawValue, privacy: .public), fallback=\(voice.identifier, privacy: .public)"
            )
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * (isSentence ? 0.96 : 0.90)
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.0
        activeUtteranceID = ObjectIdentifier(utterance)
        ensureSynthesizer().speak(utterance)
    }

    private nonisolated static func resolveBestVoiceIdentifiers() -> [ClipSpeechAccent: String] {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.identifier.localizedCaseInsensitiveContains("eloquence")
                && !$0.identifier.localizedCaseInsensitiveContains("speech.synthesis.voice")
        }
        let orders: [(ClipSpeechAccent, [String])] = [
            (.british, ["en-GB", "en-AU", "en-US"]), (.american, ["en-US", "en-GB"]), (.australian, ["en-AU", "en-GB", "en-US"]),
        ]
        return Dictionary(uniqueKeysWithValues: orders.compactMap { accent, langs in
            langs.lazy.compactMap { lang in
                voices.filter { $0.language.caseInsensitiveCompare(lang) == .orderedSame }
                    .min(by: voicePreferenceOrder)?.identifier
            }.first.map { (accent, $0) }
        })
    }

    private nonisolated static func voicePreferenceOrder(_ lhs: AVSpeechSynthesisVoice, _ rhs: AVSpeechSynthesisVoice) -> Bool {
        if lhs.quality.rawValue != rhs.quality.rawValue { return lhs.quality.rawValue > rhs.quality.rawValue }
        let tiers = ["premium", "natural", "enhanced"]
        func rank(_ id: String) -> Int {
            let l = id.lowercased()
            if let idx = tiers.firstIndex(where: l.contains) { return 4 - idx }
            return (l.contains("compact") && !l.contains("super-compact")) ? 1 : 0
        }
        let (lr, rr) = (rank(lhs.identifier), rank(rhs.identifier))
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
