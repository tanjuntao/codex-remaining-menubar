import Foundation

enum UsageProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case codex
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        }
    }

    var panelTitle: String { "\(displayName) Usage" }

    var menuBarIconName: String {
        switch self {
        case .codex: return "gauge.with.dots.needle.33percent"
        case .gemini: return "sparkles"
        }
    }

    var fullUsageURL: URL? {
        switch self {
        case .codex: return URL(string: "https://chatgpt.com/codex/settings/usage")
        case .gemini: return URL(string: "https://one.google.com/ai")
        }
    }

    var fullUsageLabel: String {
        switch self {
        case .codex: return "完整 Usage"
        case .gemini: return "Google AI 订阅"
        }
    }
}
