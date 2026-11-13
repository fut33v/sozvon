import Foundation

enum PlaybackAudioMode: String, CaseIterable, Identifiable {
    case primary
    case mixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .primary:
            return "Собеседник"
        case .mixed:
            return "Оба"
        }
    }
}
