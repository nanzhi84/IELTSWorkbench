import AppKit
import AVFoundation
import CoreServices
import IELTSData
import Observation

enum ClipPhoneticLookupState: Equatable, Sendable {
    case notApplicable, loading, resolved(String), unavailable
    var ipaText: String? { if case .resolved(let ipa) = self { return ipa } else { return nil } }
}

@MainActor
final class LocalDictionaryPhonetics {
    static let shared = LocalDictionaryPhonetics()

    enum CacheLookupResult { case hit(PhoneticFormatter.ParsedPronunciation?), miss }
    private struct CacheKey: Hashable, Sendable { let term: String; let accent: ClipSpeechAccent }

    private static let edgeTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’()[].,;:"))
    private static let lookupQueue = DispatchQueue(label: "ielts.workbench.clips.dictionary-phonetics", qos: .utility)
    private let cache = BoundedValueCache<CacheKey, PhoneticFormatter.ParsedPronunciation?>(countLimit: 128)
    private var inFlightTasks: [CacheKey: Task<PhoneticFormatter.ParsedPronunciation?, Never>] = [:]
    private init() {}

    static func canLookup(_ term: String) -> Bool { normalizeLookupTerm(term) != nil }

    static func lookupKey(for term: String, accent: ClipSpeechAccent) -> String {
        let cleaned = term.dsTrimmed
        return cleaned.isEmpty ? "" : "\(cleaned.lowercased())|\(accent.rawValue)"
    }

    func cachedLookup(for term: String, accent: ClipSpeechAccent) -> CacheLookupResult {
        guard let cleaned = Self.normalizeLookupTerm(term) else { return .hit(nil) }
        return cache.value(for: CacheKey(term: cleaned.lowercased(), accent: accent)).map(CacheLookupResult.hit) ?? .miss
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
            await withCheckedContinuation { cont in
                Self.lookupQueue.async {
                    let cf = cleaned as CFString
                    let def = DCSCopyTextDefinition(nil, cf, CFRangeMake(0, CFStringGetLength(cf)))?.takeRetainedValue() as String?
                    cont.resume(returning: def.flatMap {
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
        LocalDictionaryPhonetics.shared.cachedOrResolved(for: term, accent: accent, resolvedKey: key, resolved: pronunciation)?.ipa
    }

    func state(for term: String, accent: ClipSpeechAccent, isFullSentence: Bool) -> ClipPhoneticLookupState {
        guard !isFullSentence, LocalDictionaryPhonetics.canLookup(term) else { return .notApplicable }
        let targetKey = LocalDictionaryPhonetics.lookupKey(for: term, accent: accent)
        if !targetKey.isEmpty && key == targetKey && isLoaded { return pronunciation.map { .resolved($0.ipa) } ?? .unavailable }
        switch LocalDictionaryPhonetics.shared.cachedLookup(for: term, accent: accent) {
        case .hit(let parsed): return parsed.map { .resolved($0.ipa) } ?? .unavailable
        case .miss: return .loading
        }
    }

    static func load(term: String?, key: String, accent: ClipSpeechAccent) async -> Self? {
        guard !key.isEmpty, let term else { return Self() }
        let fetched = await LocalDictionaryPhonetics.shared.resolvePronunciation(for: term, preferredAccent: accent)
        return Task.isCancelled ? nil : Self(key: key, pronunciation: fetched, isLoaded: true)
    }
}

private final class ClipSpeechSynthesizerDelegateProxy: NSObject, AVSpeechSynthesizerDelegate {
    private let onEnd: @Sendable (ObjectIdentifier) -> Void

    init(onEnd: @escaping @Sendable (ObjectIdentifier) -> Void) {
        self.onEnd = onEnd
        super.init()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onEnd(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onEnd(ObjectIdentifier(utterance))
    }
}

@Observable
@MainActor
final class ClipSpeechPlayer {
    private static var cachedVoicesByAccent: [ClipSpeechAccent: AVSpeechSynthesisVoice]?
    private static var voicePreloadTask: Task<Void, Never>?
    private static var loggedMissingVoiceAccents: Set<ClipSpeechAccent> = []

    private let preferences: WorkbenchPreferencesStore

    var accent: ClipSpeechAccent {
        get { preferences.speechAccent }
        set {
            if preferences.speechAccent != newValue {
                preferences.speechAccent = newValue
            }
        }
    }
    private(set) var activePlaybackKey: String?
    private(set) var isVoiceAvailable = true
    @ObservationIgnored var onUnavailable: ((String) -> Void)?

    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var synthesizerDelegate: ClipSpeechSynthesizerDelegateProxy?
    @ObservationIgnored private var activeUtteranceID: ObjectIdentifier?
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var pendingSpeakTask: Task<Void, Never>?
    @ObservationIgnored private var isTornDown = false

    init(preferences: WorkbenchPreferencesStore? = nil) {
        self.preferences = preferences ?? .shared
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
        let proxy: ClipSpeechSynthesizerDelegateProxy
        if let existing = synthesizerDelegate {
            proxy = existing
        } else {
            let created = ClipSpeechSynthesizerDelegateProxy { [weak self] id in
                Task { @MainActor [weak self] in
                    self?.handleUtteranceEnded(id, generation: self?.playbackGeneration ?? 0)
                }
            }
            synthesizerDelegate = created
            proxy = created
        }
        if synth.delegate == nil { synth.delegate = proxy }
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
        if toggleIfActive && activePlaybackKey == key { return stop() }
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
                try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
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
        synthesizerDelegate = nil
    }

    private func speakPrepared(text: String, isSentence: Bool, generation: UInt64) {
        guard !isTornDown, playbackGeneration == generation else { return }
        let preferred = Self.cachedVoicesByAccent?[accent] ?? AVSpeechSynthesisVoice(language: accent.rawValue)
        guard let voice = preferred ?? AVSpeechSynthesisVoice(language: "en-GB") ?? AVSpeechSynthesisVoice(language: "en-US") else {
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
        if preferred == nil, Self.loggedMissingVoiceAccents.insert(accent).inserted {
            ObsLog.ui.warning("TTS voice missing for accent=\(self.accent.rawValue, privacy: .public), fallback=\(voice.identifier, privacy: .public)")
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * (isSentence ? 0.96 : 0.90)
        (utterance.pitchMultiplier, utterance.preUtteranceDelay, utterance.postUtteranceDelay) = (1.0, 0.0, 0.0)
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

@MainActor
enum ClipsOverlayHelpers {
    static func dismissTransientOverlays(speechPlayer: ClipSpeechPlayer? = nil) {
        speechPlayer?.stop()
        LocalDictionaryPopoverPresenter.shared.dismiss()
        DesktopMenuManager.shared.closeActiveMenu(animated: false)
    }
    static func clearFirstResponder() { NSApp.keyWindow?.makeFirstResponder(nil) }
}
