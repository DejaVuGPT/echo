import Foundation

package enum ToastSource {
    case session
    case menu
}

package enum OverlayMode: Equatable {
    case hidden
    case recording
    case polishing
    case toast(message: String, isError: Bool)

    package func allowsToast(from source: ToastSource) -> Bool {
        switch self {
        case .recording, .polishing: return source == .session
        case .hidden, .toast: return true
        }
    }
}

package struct HistoryMenuTime {
    private let today = DateFormatter()
    private let otherDay = DateFormatter()

    package init() {
        today.locale = Locale(identifier: "en_US_POSIX")
        otherDay.locale = today.locale
        today.dateFormat = "HH:mm"
        otherDay.dateFormat = "MM-dd HH:mm"
    }

    package func string(from date: Date) -> String {
        let formatter = Calendar.current.isDateInToday(date) ? today : otherDay
        return formatter.string(from: date)
    }
}

extension LLMConfig {
    package func missingKeyWarning(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard enabled, resolvedAPIKey(environment: environment).isEmpty else { return nil }
        return "已开启润色但未配置 LLM Key，请在 config.json 填写 llm.apiKey 或设 llm.enabled=false"
    }
}
