import Foundation

public enum ImmiBridgeServiceMode: String, Codable, Sendable {
    case running, paused, stopped
    public var displayName: String {
        switch self { case .running: return "运行中"; case .paused: return "已暂停"; case .stopped: return "已停止" }
    }
}
