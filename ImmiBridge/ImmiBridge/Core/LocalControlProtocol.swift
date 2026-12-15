import Foundation

public enum ImmiBridgeControlCommand: String, Codable, Sendable {
    case status, serviceStart, servicePause, serviceStop, serviceRestart
    case performanceSet, matchingSet, deletionSet, deletionResume, uploadSet, uploadRun
    case settingsGet, settingsSet, check, matchFull, preview, enroll, rebaseline
    case diagnoseMatches, matchDiagnostics, audit
    case missingRemotes, archiveMissingRemotes
    case plan, matches, adopt, keepConflicts, apply, cancelPlan, reconcile, history, logs, openWeb
}

public struct ImmiBridgeControlRequest: Codable, Equatable, Sendable {
    public var version = 1
    public var id = UUID()
    public var session: String?
    public var command: ImmiBridgeControlCommand
    public var enabled: Bool?
    public var windowMinutes: Double?
    public var percent: Double?
    public var dailyGuardEnabled: Bool?
    public var dailyCount: Int?
    public var dailyPercent: Double?
    public var dailyRemoteCount: Int?
    public var planID: UUID?
    public var fingerprint: String?
    public var reviewToken: String?
    public var confirm = false
    public var limit = 100
    public init(command: ImmiBridgeControlCommand) { self.command = command }
}

public struct ImmiBridgeControlStatus: Codable, Sendable {
    public let appRunning: Bool
    public let service: ImmiBridgeServiceMode
    public let busy: Bool
    public let activity: String
    public let safetyReady: Bool
    public let safetyPause: String?
    public let matchingEnabled: Bool
    public let deletionEnabled: Bool
    public let uploadEnabled: Bool
    public let totalSources: Int
    public let resourceMappings: Int
    public let pendingMatches: Int
    public let unconfirmedRequests: Int
    public let conflicts: Int
    public let nextCheck: Date?
    public let lastCompleted: Date?
    public let formalAccessLocked: Bool
    public let controlEndpoint: String?
    public var indexProgress: ForwardIndexProgress? = nil
    public var performanceMode:String? = nil
    public var forceHighPerformance:Bool? = nil
    public var lastFailure: ImmiBridgeControlFailureDetail? = nil
}

public struct ImmiBridgeControlFailureDetail: Codable, Sendable {
    public let occurredAt: Date
    public let stage: String
    public let summary: String
    public let errorDomain: String?
    public let errorCode: Int?
    public let underlyingDomain: String?
    public let underlyingCode: Int?
    public let attempts: Int?
}

public struct ImmiBridgeControlSettings: Codable, Sendable {
    public let windowMinutes: Double
    public let percent: Double
    public let dailyGuardEnabled: Bool
    public let dailyCount: Int
    public let dailyPercent: Double
    public let dailyRemoteCount: Int
}

public struct ImmiBridgeControlItem: Codable, Sendable {
    public let id: String
    public let sourceIDs: [String]
    public let name: String?
    public let action: String
    public let state: String?
    public let at: Date?
}

public struct ImmiBridgeControlPlan: Codable, Sendable {
    public let id: UUID
    public let fingerprint: String
    public let expiresAt: Date
    public let reasons: [String]
    public let sourceCount: Int
    public let windowSourceCount: Int?
    public let daySourceCount: Int?
    public let effectiveBaseline: Int
    public let items: [ImmiBridgeControlItem]
}

public struct ImmiBridgeControlResponse: Codable, Sendable {
    public var version = 1
    public let requestID: UUID
    public var ok: Bool
    public var code: String
    public var message: String
    public var accepted = false
    public var status: ImmiBridgeControlStatus?
    public var settings: ImmiBridgeControlSettings?
    public var plan: ImmiBridgeControlPlan?
    public var items: [ImmiBridgeControlItem]?
    public var totalItems: Int?
    public var reviewToken: String?
    public var lines: [String]?
    public init(requestID: UUID, ok: Bool, code: String = "ok", message: String) {
        self.requestID = requestID; self.ok = ok; self.code = code; self.message = message
    }
}

public struct ImmiBridgeControlEndpoint: Codable, Sendable {
    public let version: Int
    public let pid: Int32
    public let socketPath: String
    public let session: String
}

public enum ImmiBridgeControlError: Error, LocalizedError {
    case invalidArguments(String), appNotRunning, timeout, unsafePath, protocolMismatch, transport(Int32)
    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        case .appNotRunning: return "状态 App 未运行或控制入口不可用；请先打开 ImmiBridge Safety。"
        case .timeout: return "本机控制请求超时；不能据此假定任务未启动，请先查询状态。"
        case .unsafePath: return "拒绝非本人、权限不安全或类型错误的本机控制路径。"
        case .protocolMismatch: return "本机控制协议或请求版本不匹配。"
        case .transport(let code): return "本机控制连接失败（错误码 \(code)）。"
        }
    }
}
