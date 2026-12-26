import IELTSData
import SwiftUI

public struct SettingsView: View {
    private let isActive: Bool
    private let explicitObservabilityRecorder: ObservabilityRecorder?
    @ObservedObject private var preferences: WorkbenchPreferencesStore
    @Namespace private var accentNamespace
    @Environment(\.observabilityRecorder) private var envObservabilityRecorder

    @MainActor
    public init(
        isActive: Bool = true, preferences: WorkbenchPreferencesStore? = nil,
        observabilityRecorder: ObservabilityRecorder? = nil
    ) {
        self.isActive = isActive
        self.explicitObservabilityRecorder = observabilityRecorder
        self._preferences = ObservedObject(wrappedValue: preferences ?? .shared)
    }

    private var resolvedRecorder: ObservabilityRecorder? {
        explicitObservabilityRecorder ?? envObservabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
    }

    public var body: some View {
        ScrollView(.vertical) {
            accentSection
                .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                .padding(DS.Space.pageInset)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { DS.Color.canvas }
        .obsScreen("settings")
        .onChange(of: preferences.speechAccent) { previous, next in
            guard isActive else { return }
            resolvedRecorder?.recordOptimisticUpdate(
                action: "speech_accent_change", entityType: "settings", entityId: next.rawValue,
                outcome: .committed, durationMs: 0
            )
            resolvedRecorder?.recordUIEvent(
                type: .settingsChange, entityType: "settings", entityId: "speech_accent",
                meta: ["accent": next.rawValue, "previous_accent": previous.rawValue],
                surface: "settings", controlId: "settings_speech_accent"
            )
            resolvedRecorder?.recordInputEvent(
                surface: "settings", fieldName: "speech_accent", action: "change",
                contentText: next.rawValue, previousText: previous.rawValue,
                entityType: "settings", entityId: "speech_accent", trigger: "tab", outcome: "committed"
            )
        }
    }

    private var accentSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            Text("口音")
                .font(DS.Font.title)
                .foregroundStyle(DS.Color.ink)

            HStack(alignment: .center, spacing: DS.Space.s4) {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    Text("朗读与音标口音")
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.ink)
                    Text("同步应用于词句朗读、巩固冲刺与本地词典音标（当前 \(preferences.speechAccent.rawValue)）")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DS.Space.s4)
                FlatTabs(
                    items: ClipSpeechAccent.allCases,
                    selection: $preferences.speechAccent,
                    namespace: accentNamespace,
                    indicatorID: "settings-accent-pill",
                    tooltip: Self.accentTooltip,
                    title: \.displayName
                )
                .obsControlId("settings_speech_accent")
                .fixedSize()
            }
        }
    }

    private static func accentTooltip(for accent: ClipSpeechAccent) -> String {
        switch accent {
        case .british: "英式发音与 IPA 音标（en-GB）"
        case .american: "美式发音与 IPA 音标（en-US）"
        case .australian: "澳式发音与音标（en-AU）"
        }
    }
}
