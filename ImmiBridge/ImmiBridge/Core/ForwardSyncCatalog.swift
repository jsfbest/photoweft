import Foundation

struct ForwardResourceMapping: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(sourceID)|\(role)|\(remoteID)" }
    let sourceID: String
    let role: String
    let remoteID: String
    let checksum: String
    let livePhotoVideoID: String?
    var managed: Bool
    var keptByUser = false
    var originalFilename: String? = nil
}

struct ForwardMissingRemote: Codable, Equatable, Identifiable, Sendable {
    let remoteID: String
    let checksum: String
    let rootID: String
    let trashPlanID: UUID
    let observedAt: Date
    var accessAmbiguous:Bool? = nil
    var id:String {remoteID + "|" + checksum + "|" + rootID + "|" + trashPlanID.uuidString + (accessAmbiguous == true ? "|access-unverified":"")}
}

struct ForwardVoidedTrash: Codable, Hashable, Sendable {
    let remoteID:String
    let planID:UUID
}

struct ForwardSyncCatalog: Codable, Sendable {
    let scope: DeletionScope
    let baselineCount: Int
    var token: Data
    var knownDeletedIDs: Set<String> = []
    var currentIDs: Set<String>
    var mappings: [ForwardResourceMapping] = []
    var suppressedSourceIDs: Set<String> = []
    var conflicts: [String] = []
    var lastHealthyAt: Date
    var previousCount: Int? = nil
    var recentDeletedCount = 0
    var voidedTrashPlans: Set<UUID> = []
    // Keep legacy batch decisions intact; all new decisions are scoped to one asset and operation.
    var voidedTrashOperations: Set<ForwardVoidedTrash>? = nil
    var matching: ForwardMatchingState? = nil
    var deletionEvents: [ForwardSourceDeletionEvent]? = nil
    var deletionEventHistoryVersion: Int? = nil
    var missingRemoteAssets: [ForwardMissingRemote]? = nil
    var archivedRemoteAssets: [ForwardMissingRemote]? = nil
    var lastHistoricalRemoteAuditAt: Date? = nil
    var archivedRemoteIDs:Set<String> {Set((archivedRemoteAssets ?? []).map(\.remoteID))}

    func missingRemoteCandidate(_ id:String, operations:[DeletionOperation], now:Date = Date(), accessAmbiguous:Bool = false) -> ForwardMissingRemote? {
        let refs = mappings.filter {$0.remoteID == id}
        guard !refs.isEmpty, Set(refs.map(\.checksum)).count == 1 else {return nil}
        let roots = Set(mappings.filter {($0.remoteID == id && $0.role != "pairedVideo") || $0.livePhotoVideoID == id}.map(\.remoteID))
        for root in roots.sorted() {
            let rootRefs = mappings.filter {$0.remoteID == root && $0.role != "pairedVideo"}
            if let last = operations.last(where:{$0.scope == scope && $0.target.remoteID == root}),last.status == .trashed,
               Set(rootRefs.map(\.checksum)) == [last.target.checksum], Set(rootRefs.map(\.sourceID)) == Set(last.target.sourceIDs) {
                return ForwardMissingRemote(remoteID:id,checksum:refs[0].checksum,rootID:root,trashPlanID:last.planID,observedAt:now,accessAmbiguous:accessAmbiguous)
            }
        }
        return nil
    }

    mutating func merge(_ mappings: [ForwardResourceMapping]) throws {
        var positions:[String:Int] = [:]
        for (index,existing) in self.mappings.enumerated() {
            guard positions.updateValue(index,forKey:existing.id) == nil else {throw DeletionSafetyError.invalidTargets}
        }
        for mapping in mappings {
            guard currentIDs.contains(mapping.sourceID), !mapping.checksum.isEmpty,
                  !mapping.remoteID.isEmpty, !mapping.role.isEmpty else { throw DeletionSafetyError.invalidTargets }
            if let index = positions[mapping.id] {
                // Never silently grant ownership or erase a user's keep decision during rematching.
                guard self.mappings[index].checksum == mapping.checksum else { throw DeletionSafetyError.remoteMismatch }
                let old = self.mappings[index]
                self.mappings[index] = ForwardResourceMapping(sourceID: old.sourceID, role: old.role,
                  remoteID: old.remoteID, checksum: old.checksum, livePhotoVideoID: mapping.livePhotoVideoID,
                  managed: old.managed, keptByUser: old.keptByUser, originalFilename: mapping.originalFilename ?? old.originalFilename)
            } else {positions[mapping.id] = self.mappings.count;self.mappings.append(mapping)}
        }
    }

    mutating func adoptMatches() {
        for index in mappings.indices where !mappings[index].keptByUser && currentIDs.contains(mappings[index].sourceID) { mappings[index].managed = true }
    }

    /// Persisted mappings were checksum/owner verified when associated. The current
    /// account and Photos inventory must be rechecked before calling this on upgrade.
    /// Permission is automatic; each eventual write still revalidates the remote asset.
    mutating func automaticallyManageVerifiedMatches() {
        guard !TestEnvironmentBoundary.productionReadOnly else { return }
        let conflicts = Set(self.conflicts)
        let archived = archivedRemoteIDs
        for index in mappings.indices {
            let mapping = mappings[index]
            guard !mapping.keptByUser, !conflicts.contains(mapping.remoteID), !archived.contains(mapping.remoteID),
                  !suppressedSourceIDs.contains(mapping.sourceID),
                  currentIDs.contains(mapping.sourceID) || knownDeletedIDs.contains(mapping.sourceID) else { continue }
            mappings[index].managed = true
        }
    }

    mutating func keepConflicts() {
        for index in mappings.indices where conflicts.contains(mappings[index].remoteID) {
            mappings[index].managed = false; mappings[index].keptByUser = true
        }
        conflicts = []
    }

    mutating func applyInventory(ids: Set<String>, deletedIDs: Set<String>, token: Data, now: Date) throws {
        guard !ids.isEmpty, !token.isEmpty else { throw DeletionSafetyError.unsafeObservation }
        previousCount = currentIDs.count
        let timestamped = Set((deletionEvents ?? []).map(\.sourceID))
        var events = (deletionEvents ?? []).filter { now.timeIntervalSince($0.observedAt) <= 86400 }
        // Only truly untimestamped legacy evidence is migrated once. Expired timestamps
        // are not new deletions, even on the first run after upgrading an old catalog.
        let historicalWithoutTime = deletionEventHistoryVersion == 1 ? []:knownDeletedIDs.subtracting(ids).subtracting(timestamped)
        let newlyDeleted = deletedIDs.subtracting(ids).subtracting(knownDeletedIDs).union(historicalWithoutTime)
        events.append(contentsOf: newlyDeleted.sorted().map { ForwardSourceDeletionEvent(sourceID: $0, observedAt: now) })
        deletionEvents = events
        deletionEventHistoryVersion = 1
        recentDeletedCount = events.filter { now.timeIntervalSince($0.observedAt) <= 3600 }.count
        currentIDs = ids
        knownDeletedIDs.formUnion(deletedIDs)
        knownDeletedIDs.subtract(ids)
        self.token = token; lastHealthyAt = now
    }

    /// Only managed roots with affirmative deletion evidence are candidates. Shared remote assets
    func relevantRemoteIDs(operations: [DeletionOperation], includeHistory: Bool = true) -> Set<String> {
        let archived = archivedRemoteIDs
        var historical = Set<String>()
        for operation in operations where operation.scope == scope {
            if operation.status == .trashed {historical.insert(operation.target.remoteID)}
            else {historical.remove(operation.target.remoteID)}
        }
        historical.formUnion(mappings.filter {historical.contains($0.remoteID)}.compactMap(\.livePhotoVideoID))
        return Set(mappings.filter { mapping in
            if archived.contains(mapping.remoteID) {return false}
            if !currentIDs.contains(mapping.sourceID) { return includeHistory || !historical.contains(mapping.remoteID) }
            let status = operations.last { $0.target.remoteID == mapping.remoteID && $0.scope == scope }?.status
            return status == .trashed || status == .restoreNotApplied
        }.map(\.remoteID))
    }

    /// A linked movie must belong to this source association and must not be
    /// retained by another live, unmanaged, or explicitly kept reference.
    func hasUnsafePairedVideoReferences(rootID: String, linkedID: String, forDeletion: Bool = true) -> Bool {
        let sources = Set(mappings.filter {$0.remoteID == rootID}.map(\.sourceID))
        guard mappings.contains(where: {$0.remoteID == linkedID && $0.role == "pairedVideo" && sources.contains($0.sourceID)}) else {return true}
        // Restoring our own verified root adds data; retained references only
        // prohibit removing the shared movie, not restoring it.
        guard forDeletion else {return false}
        return mappings.contains { mapping in
            if mapping.remoteID == linkedID {
                return mapping.keptByUser || (!sources.contains(mapping.sourceID) &&
                    (currentIDs.contains(mapping.sourceID) || !mapping.managed))
            }
            return mapping.remoteID != rootID && mapping.livePhotoVideoID == linkedID &&
                (currentIDs.contains(mapping.sourceID) || mapping.keptByUser || !mapping.managed)
        }
    }

    /// Only managed roots with affirmative deletion evidence are candidates. Shared remote assets
    /// remain untouched while any mapped source lives; linked motion videos are never standalone deletes.
    mutating func plan(remotes: [String: ForwardRemoteAsset], operations: [DeletionOperation], consideredRemoteIDs: Set<String>? = nil) throws -> (trash: [DeletionTarget], restore: [DeletionTarget]) {
        var trash: [DeletionTarget] = []; var restore: [DeletionTarget] = []
        let groups = Dictionary(grouping: mappings, by: \.remoteID)
        let archived = archivedRemoteIDs
        if let consideredRemoteIDs {
            conflicts.removeAll {consideredRemoteIDs.contains($0) || archived.contains($0)}
            let examinedSources = Set(mappings.filter {consideredRemoteIDs.contains($0.remoteID)}.map(\.sourceID))
            // A source may have several resource versions. Keep its suppression while
            // any unexamined reference could still account for the saved decision.
            let retained = Set(mappings.filter {!consideredRemoteIDs.contains($0.remoteID) && suppressedSourceIDs.contains($0.sourceID)}.map(\.sourceID))
            suppressedSourceIDs.subtract(examinedSources)
            suppressedSourceIDs.formUnion(retained)
        } else {suppressedSourceIDs = [];conflicts = []}
        for remoteID in groups.keys.sorted() {
            if archived.contains(remoteID) {continue}
            if let consideredRemoteIDs, !consideredRemoteIDs.contains(remoteID) { continue }
            let refs = groups[remoteID]!
            guard let remote = remotes[remoteID] else { throw DeletionSafetyError.remoteMismatch }
            guard remote.id == remoteID, remote.ownerID == scope.ownerID, remote.isInternal,
                  refs.allSatisfy({ $0.checksum == remote.checksum }) else { throw DeletionSafetyError.remoteMismatch }
            let sources = Set(refs.map(\.sourceID))
            let present = sources.intersection(currentIDs)
            let lastOperation = operations.last { $0.target.remoteID == remoteID && $0.scope == scope }
            if remote.isTrashed { suppressedSourceIDs.formUnion(sources) }
            if !remote.isTrashed, let operation = lastOperation, (operation.status == .trashed || operation.status == .restoreNotApplied) {
                if voidedTrashOperations == nil {voidedTrashOperations = []}
                voidedTrashOperations?.insert(ForwardVoidedTrash(remoteID:remoteID,planID:operation.planID))
            }
            if refs.allSatisfy({ $0.role == "pairedVideo" }) { continue }
            guard refs.allSatisfy({ $0.managed && !$0.keptByUser }) else { continue }
            // The root's expected linked video must be known. It is retained, not independently trashed.
            if let linked = remote.livePhotoVideoID {
                guard refs.contains(where: { $0.livePhotoVideoID == linked }),
                      !hasUnsafePairedVideoReferences(rootID:remoteID,linkedID:linked,forDeletion:present.isEmpty) else {
                    conflicts.append(remoteID); continue
                }
            }
            let target = DeletionTarget(sourceIDs: sources.sorted(), remoteID: remoteID, checksum: remote.checksum)
            if !present.isEmpty {
                if remote.isTrashed && (lastOperation?.status == .trashed || lastOperation?.status == .restoreNotApplied) {
                    let voided = voidedTrashPlans.contains(lastOperation!.planID) ||
                      voidedTrashOperations?.contains(ForwardVoidedTrash(remoteID:remoteID,planID:lastOperation!.planID)) == true
                    // A partial restore of a multi-source mapping needs review, not a guessed restore.
                    if !voided, present == sources { restore.append(target) } else { conflicts.append(remoteID) }
                }
                continue
            }
            guard sources.isSubset(of: knownDeletedIDs) else { continue }
            if !remote.isTrashed && lastOperation?.status == .trashed {
                // A user restored Immich while Photos stayed deleted: never automatically delete it again.
                conflicts.append(remoteID); continue
            }
            if !remote.isTrashed {
                // An unindexed live source could share this checksum. Turning off automatic
                // matching must not bypass reference protection or permit a stale hash.
                guard let matching, !currentIDs.contains(where: { matching.needsIndex($0) }),
                      !matching.fingerprints.contains(where: { currentIDs.contains($0.sourceID) && $0.checksum == remote.checksum && !sources.contains($0.sourceID) }) else {
                    conflicts.append(remoteID); continue
                }
                trash.append(target)
            }
        }
        return (trash, restore)
    }
}

struct ForwardRemoteAsset: Codable, Sendable {
    let id: String
    let ownerID: String
    let checksum: String
    let libraryID: String?
    let isTrashed: Bool
    let livePhotoVideoID: String?
    var isExternal: Bool? = nil
    var isInternal: Bool {libraryID == nil && isExternal != true}
}

struct ForwardInventory: Sendable {
    let ids: Set<String>
    let deletedIDs: Set<String>
    let token: Data
    var signatures: [String: String] = [:]
}

protocol ForwardPhotoSource: Sendable {
    func burstCompanionIDs(for sourceIDs: Set<String>) async throws -> Set<String>
    func diagnosticPhotoDetails(for sourceIDs: Set<String>) async throws -> [String:String]
    func inventory(since token: Data?) async throws -> ForwardInventory
    func fingerprints(for sourceIDs: Set<String>) async throws -> [ForwardResourceFingerprint]
    func fingerprints(for sourceIDs:Set<String>, maximumConcurrentReads:Int) async throws -> [ForwardResourceFingerprint]
    func matchingInventory(since token: Data, knownIDs: Set<String>, signatures: [String: String]) async throws -> ForwardInventory
}

extension ForwardPhotoSource {
    func burstCompanionIDs(for sourceIDs: Set<String>) async throws -> Set<String> {[]}
    func diagnosticPhotoDetails(for sourceIDs: Set<String>) async throws -> [String:String] {[:]}
    func fingerprints(for sourceIDs:Set<String>, maximumConcurrentReads:Int) async throws -> [ForwardResourceFingerprint] {
        try await fingerprints(for:sourceIDs)
    }

    func matchingInventory(since token: Data, knownIDs: Set<String>, signatures: [String: String]) async throws -> ForwardInventory {
        try await inventory(since: token)
    }
}

protocol ForwardImmichConnection: Sendable {
    var serverIdentity: String { get }
    func context() async throws -> (ownerID: String, trashDays: Int)
    func asset(_ id: String) async throws -> ForwardRemoteAsset
    func match(sourceID: String, role: String, checksum: String) async throws -> ForwardResourceMapping?
    func filenameCandidates(_ filename: String) async throws -> [ForwardFilenameCandidate]
    func trash(_ id: String) async throws
    func restore(_ id: String) async throws
}

extension ForwardImmichConnection {
    func filenameCandidates(_ filename: String) async throws -> [ForwardFilenameCandidate] { throw DeletionSafetyError.testEnvironmentOnly }
}

struct ForwardSyncPreview: Sendable {
    let plan: DeletionPlan
    let restores: [DeletionTarget]
    let catalog: ForwardSyncCatalog
}

/// Captures the catalog/target set approved in the preview, while re-reading source and server health
/// before every item. It has no path for trusting a filtered upload scan.
struct ForwardDeletionBackend: DeletionSafetyBackend {
    let photos: any ForwardPhotoSource
    let api: any ForwardImmichConnection
    let catalog: ForwardSyncCatalog
    let targets: [DeletionTarget]
    var strictInventory = true
    var automaticReplanning = false

    private func sourceInventory() async throws -> ForwardInventory {
        do {
        let inventory:ForwardInventory
        if !catalog.token.isEmpty, !catalog.currentIDs.isEmpty,
           let signatures = catalog.matching?.observedSignatures,
           Set(signatures.keys) == catalog.currentIDs {
            inventory = try await photos.matchingInventory(since:catalog.token,knownIDs:catalog.currentIDs,signatures:signatures)
        } else {
        // Legacy catalogs without a complete cached snapshot still need a full read.
            inventory = try await photos.inventory(since:catalog.token)
        }
        if automaticReplanning, inventory.ids != catalog.currentIDs || catalog.matching.map({inventory.signatures != $0.observedSignatures}) == true {
            throw DeletionSafetyError.automaticPlanSuperseded
        }
        return inventory
        } catch {
            if automaticReplanning, error as? DeletionSafetyError == .matchingSourceChanged {throw DeletionSafetyError.automaticPlanSuperseded}
            throw error
        }
    }

    func observe() async throws -> DeletionObservation {
        let context = try await api.context()
        guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else {
            throw DeletionSafetyError.scopeChanged
        }
        let inventory = try await sourceInventory()
        guard !strictInventory || inventory.ids == catalog.currentIDs else {ForwardSyncTrace.record("stale.backend_ids: automatic=\(automaticReplanning)");throw DeletionSafetyError.stalePlan}
        if strictInventory, let signatures = catalog.matching?.observedSignatures,
           inventory.signatures != signatures {ForwardSyncTrace.record("stale.backend_signatures: automatic=\(automaticReplanning)");throw DeletionSafetyError.stalePlan}
        return DeletionObservation(scope: catalog.scope, observedAt: Date(), baselineCount: catalog.baselineCount,
          currentCount: inventory.ids.count, targets: targets, fullyAuthorized: true, libraryAvailable: true,
          scanComplete: true, hasDeletionEvidence: true, trashEnabled: true, trashDays: context.trashDays, errors: [],
          previousCount: catalog.previousCount, recentDeletedCount: catalog.recentDeletedCount, sourceDeletionEvents: catalog.deletionEvents)
    }
    func confirmSourcesDeleted(_ target: DeletionTarget) async throws -> Bool {
        let inventory = try await sourceInventory()
        return target.sourceIDs.allSatisfy { !inventory.ids.contains($0) && catalog.knownDeletedIDs.contains($0) }
    }
    func confirmSourcesPresent(_ target: DeletionTarget) async throws -> Bool {
        let inventory = try await sourceInventory()
        return target.sourceIDs.allSatisfy { inventory.ids.contains($0) }
    }
    func remoteState(_ id: String) async throws -> DeletionRemoteState {
        let remote = try await api.asset(id)
        let expected = catalog.mappings.filter { $0.remoteID == id }
        let stillReferences = expected.contains { mapping in
            mapping.role != "pairedVideo" && remote.livePhotoVideoID != mapping.livePhotoVideoID
        } || remote.livePhotoVideoID.map {catalog.hasUnsafePairedVideoReferences(rootID:id,linkedID:$0,forDeletion:targets.contains {$0.remoteID == id})} == true
        return DeletionRemoteState(id: remote.id, ownerID: remote.ownerID, checksum: remote.checksum,
          isInternal: remote.isInternal, isTrashed: remote.isTrashed, hasUnresolvedReferences: stillReferences)
    }
    func trash(_ id: String) async throws { try await api.trash(id) }
    func restore(_ id: String) async throws { try await api.restore(id) }
}

actor ForwardSyncService {
    let safety: DeletionSafetyController
    private let photos: any ForwardPhotoSource
    private let api: any ForwardImmichConnection
    private var busy = false

    init(safety: DeletionSafetyController, photos: any ForwardPhotoSource, api: any ForwardImmichConnection) {
        self.safety = safety; self.photos = photos; self.api = api
    }

    private func requireRunning() async throws {
        guard await safety.snapshot().effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
    }

    private func recordFailure(_ error: Error, stage:String) async {
        if error as? DeletionSafetyError == .automaticPlanSuperseded {return}
        if error as? DeletionSafetyError == .serviceNotRunning { return }
        let cancelled = error is CancellationError || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled)
        if cancelled, await safety.snapshot().effectiveServiceMode != .running { return }
        await safety.reportFailure(error, stage:stage)
    }

    func enroll() async throws {
        try await requireRunning()
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            guard await safety.snapshot().catalog == nil else { throw DeletionSafetyError.scopeChanged }
            let context = try await api.context()
            let inventory = try await photos.inventory(since: nil)
            guard !inventory.ids.isEmpty, !inventory.token.isEmpty else { throw DeletionSafetyError.unsafeObservation }
            let scope = DeletionScope(server: api.serverIdentity, ownerID: context.ownerID, libraryID: UUID().uuidString)
            var catalog = ForwardSyncCatalog(scope: scope, baselineCount: inventory.ids.count, token: inventory.token,
              currentIDs: inventory.ids, lastHealthyAt: Date())
            catalog.matching = ForwardMatchingState()
            try await safety.saveCatalog(catalog)
        } catch { await recordFailure(error, stage:"建立基线"); throw error }
    }

    /// Explicit recovery from expired history. Old mappings are archived, never silently re-armed.
    func rebaseline() async throws {
        try await requireRunning()
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            let state = await safety.snapshot()
            guard !state.enabled, let old = state.catalog else { throw DeletionSafetyError.disabled }
            let context = try await api.context()
            guard api.serverIdentity == old.scope.server, context.ownerID == old.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
            let inventory = try await photos.inventory(since: nil)
            guard !inventory.ids.isEmpty, !inventory.token.isEmpty else { throw DeletionSafetyError.unsafeObservation }
            let scope = DeletionScope(server: old.scope.server, ownerID: old.scope.ownerID, libraryID: UUID().uuidString)
            var catalog = ForwardSyncCatalog(scope: scope, baselineCount: inventory.ids.count, token: inventory.token,
              currentIDs: inventory.ids, lastHealthyAt: Date())
            catalog.matching = ForwardMatchingState()
            try await safety.rebaselineCatalog(catalog)
        } catch { await recordFailure(error, stage:"重新建立基线"); throw error }
    }

    /// Explicit foreground scan may read all originals. Background matching uses bounded batches
    /// and persistent fingerprints, so a late phone upload never causes another iCloud export.
    func matchExisting() async throws {
        _ = try await synchronizeMatching(force: true)
    }

    /// Diagnostic candidates never become mappings or deletion permissions.
    func diagnoseUnassociated(limit: Int = 1000) async throws -> ForwardMatchDiagnosticReport {
        guard (1...5000).contains(limit) else {throw DeletionSafetyError.invalidLimits}
        try await requireRunning()
        guard !busy else {throw DeletionSafetyError.busy}
        busy = true;defer {busy = false}
        guard let catalog = await safety.snapshot().catalog, let matching = catalog.matching else {throw DeletionSafetyError.disabled}
        let context = try await api.context()
        guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else {throw DeletionSafetyError.scopeChanged}
        let unassociated = catalog.currentIDs.subtracting(matching.associatedSourceIDs(in:catalog))
        let grouped = Dictionary(grouping:matching.fingerprints.filter {$0.role != "adjustments" && unassociated.contains($0.sourceID)},by:\.sourceID)
        let selectedIDs = Array(grouped.keys.sorted().prefix(limit))
        let photoDetails = try await photos.diagnosticPhotoDetails(for:Set(selectedIDs))
        var result: [ForwardMatchDiagnosis] = []
        var cache: [String:[ForwardFilenameCandidate]] = [:]
        for id in selectedIDs {
            try Task.checkCancellation()
            let resources = grouped[id]!
            let names = Set(resources.compactMap(\.originalFilename))
            if matching.burstCompanionSourceIDs?.contains(id) == true {
                var row = ForwardMatchDiagnosis(sourceID:id,filename:names.sorted().first ?? "",result:"source_burst_companion",candidateIDs:[])
                row.photoDetails = photoDetails[id];result.append(row);continue
            }
            var candidates: [ForwardFilenameCandidate] = []
            for name in names.sorted() {
                let key = name.lowercased()
                if let saved = cache[key] {candidates += saved}
                else {let found = try await api.filenameCandidates(name);cache[key] = found;candidates += found}
            }
            let hashes = Set(resources.map(\.checksum))
            let exact = candidates.filter {hashes.contains($0.checksum)}
            let status = exact.contains(where:{!$0.isExternal && !$0.isTrashed}) ? "exact_active_asset" :
              exact.contains(where:{!$0.isExternal && $0.isTrashed}) ? "exact_asset_in_trash" :
              !exact.isEmpty ? "exact_external_asset" : candidates.isEmpty ? "not_found_by_checksum_or_filename" : "same_filename_different_content"
            var row = ForwardMatchDiagnosis(sourceID:id,filename:names.sorted().first ?? "",result:status,candidateIDs:Set((exact.isEmpty ? candidates:exact).map(\.id)).sorted())
            row.photoDetails = photoDetails[id];result.append(row)
        }
        let after = try await api.context()
        guard after.ownerID == context.ownerID else {throw DeletionSafetyError.scopeChanged}
        return ForwardMatchDiagnosticReport(items:result,totalSources:unassociated.count)
    }

    func setMatchingEnabled(_ enabled: Bool) async throws {
        guard !busy else { throw DeletionSafetyError.busy }
        try await safety.setMatchingEnabled(enabled)
    }

    @discardableResult
    func synchronizeMatching(force: Bool = false, allowHashing: Bool = true, now: Date = Date(), fullInventory: Bool = false, retryPendingNow: Bool = false, automaticReplanning:Bool = false) async throws -> ForwardMatchingState {
        try await requireRunning()
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            guard var catalog = await safety.snapshot().catalog else { throw DeletionSafetyError.disabled }
            var matching = catalog.matching ?? ForwardMatchingState()
            let context = try await api.context()
            guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
            let before: ForwardInventory
            if force || fullInventory || matching.lastFullInventoryAt == nil || now.timeIntervalSince(matching.lastFullInventoryAt!) >= 86400 {
                before = try await photos.inventory(since: catalog.token)
                matching.lastFullInventoryAt = now
            } else {
                before = try await photos.matchingInventory(since: catalog.token, knownIDs: catalog.currentIDs, signatures: matching.observedSignatures)
            }
            guard before.ids.allSatisfy({ before.signatures[$0] != nil }) else { throw DeletionSafetyError.unsafeObservation }
            try catalog.applyInventory(ids: before.ids, deletedIDs: before.deletedIDs, token: before.token, now: now)
            if matching.pairedVideoResourceVersion != 2 {
                let pairedIDs = Set(catalog.mappings.filter {$0.role == "pairedVideo"}.map(\.remoteID))
                let missingPairs = Set(catalog.mappings.filter { mapping in
                    guard let linked = mapping.livePhotoVideoID else {return false}
                    return !pairedIDs.contains(linked)
                }.map(\.sourceID))
                matching.preparePairedVideoUpgrade(currentIDs:before.ids, missingPairedSourceIDs:missingPairs)
                catalog.matching = matching
                try await safety.saveCatalog(catalog)
            }
            if matching.lookupCompletedKeys == nil {
                matching.lookupCompletedKeys = [];catalog.matching = matching
                try await safety.saveCatalog(catalog)
            }
            let changedIDs = matching.unindexedIDs(before)
            let newlyChanged = Set(changedIDs.filter { matching.observedSignatures[$0] != before.signatures[$0] })
            let prioritized = newlyChanged.sorted() + changedIDs.subtracting(newlyChanged).sorted()
            let highPerformance = matching.usesHighPerformance(in:catalog)
            let sourceLimit = highPerformance ? ForwardMatchingState.initialSourceBatchSize:ForwardMatchingState.sourceBatchSize
            let selected = force ? before.ids : (allowHashing ? Set(prioritized.prefix(sourceLimit)) : [])
            matching.prepareBurstClassification(in:catalog)
            let classify = Set((matching.pendingBurstClassificationIDs ?? []).intersection(before.ids).sorted().prefix(sourceLimit))
                .union((matching.burstCompanionSourceIDs ?? []).intersection(before.ids)).union(selected)
            let companions = try await photos.burstCompanionIDs(for:classify)
            guard companions.isSubset(of:classify) else {throw DeletionSafetyError.unsafeObservation}
            matching.burstCompanionSourceIDs = (matching.burstCompanionSourceIDs ?? []).subtracting(classify).union(companions).intersection(before.ids)
            matching.pendingBurstClassificationIDs?.subtract(classify)
            matching.pendingBurstClassificationIDs?.formIntersection(before.ids)
            var fresh: [ForwardResourceFingerprint] = []
            if !selected.isEmpty {
                fresh = try await photos.fingerprints(for:selected,maximumConcurrentReads:highPerformance ? ForwardMatchingState.hashConcurrency:1)
                guard Set(fresh.map(\.sourceID)) == selected,
                      Set(fresh.map(\.key)).count == fresh.count,
                      fresh.allSatisfy({ !$0.role.isEmpty && !$0.checksum.isEmpty }) else { throw DeletionSafetyError.invalidTargets }
            }
            let after = try await photos.matchingInventory(since: before.token, knownIDs: before.ids, signatures: before.signatures)
            guard before.ids == after.ids, before.signatures == after.signatures else { throw DeletionSafetyError.matchingSourceChanged }
            try catalog.applyInventory(ids: after.ids, deletedIDs: after.deletedIDs, token: after.token, now: now)
            // Drop only cache entries, never historical deletion mappings.
            matching.fingerprints.removeAll { !after.ids.contains($0.sourceID) || selected.contains($0.sourceID) }
            matching.fingerprints.append(contentsOf: fresh)
            matching.indexedSignatures = matching.indexedSignatures.filter { after.ids.contains($0.key) }
            for id in selected { matching.indexedSignatures[id] = after.signatures[id] }
            matching.pairedVideoReindexIDs?.subtract(selected)
            matching.pairedVideoReindexIDs?.formIntersection(after.ids)
            matching.observedSignatures = after.signatures
            catalog.matching = matching
            // Commit each completed hash batch before network work. Network failure or
            // restart can retry lookups without reading those originals again.
            let activeKeys = Set(matching.fingerprints.map(\.key))
            matching.lookupCompletedKeys = (matching.lookupCompletedKeys ?? []).filter {activeKeys.contains($0)}
            catalog.matching = matching
            try await safety.saveCatalog(catalog)
            let pending = matching.unmatched(in:catalog)
            let automaticRetryDue = force || matching.nextAttemptAt == nil || now >= matching.nextAttemptAt!
            let shouldRetry = automaticRetryDue || retryPendingNow
            let limit = highPerformance ? ForwardMatchingState.initialLookupBatchSize:ForwardMatchingState.lookupBatchSize
            let unattempted = matching.unattempted(in:catalog)
            let uncheckedKeys = Set(unattempted.map(\.key))
            var candidates = unattempted
            if shouldRetry {
                let start = pending.isEmpty ? 0:matching.retryCursor % pending.count
                let rotated = Array(pending.dropFirst(start)) + Array(pending.prefix(start))
                let retries = rotated.filter {!uncheckedKeys.contains($0.key)}
                let reserved = min(limit / 4,retries.count)
                candidates = Array(retries.prefix(reserved)) + candidates + Array(retries.dropFirst(reserved))
            }
            if force {candidates = matching.fingerprints.filter {$0.role != "adjustments"}}
            let lookups = force ? candidates:Array(candidates.prefix(limit))
            let connection = api
            let results = try await forwardConcurrentMap(lookups,limit:highPerformance ? ForwardMatchingState.lookupConcurrency:1) {fingerprint in
                try await connection.match(sourceID:fingerprint.sourceID,role:fingerprint.role,checksum:fingerprint.checksum)
            }
            var verifiedMappings:[ForwardResourceMapping] = []
            for (fingerprint,result) in zip(lookups,results) {
                if var mapping = result {
                    guard mapping.sourceID == fingerprint.sourceID, mapping.role == fingerprint.role,
                          mapping.checksum == fingerprint.checksum else {throw DeletionSafetyError.remoteMismatch}
                    mapping.managed = false;mapping.originalFilename = fingerprint.originalFilename
                    verifiedMappings.append(mapping)
                }
            }
            let oldPairs = Set(catalog.mappings.filter {$0.role == "pairedVideo"}.map(\.remoteID))
            let missingPairRoots = Set(catalog.mappings.filter { mapping in
                guard let linked = mapping.livePhotoVideoID else {return false}
                return catalog.conflicts.contains(mapping.remoteID) && !oldPairs.contains(linked)
            }.map(\.remoteID))
            try catalog.merge(verifiedMappings)
            let newPairs = Set(verifiedMappings.filter {$0.role == "pairedVideo"}.map(\.remoteID))
            let snapshot = await safety.snapshot()
            let rootsToRecheck = Dictionary(grouping:catalog.mappings.filter { mapping in
                guard let linked = mapping.livePhotoVideoID else {return false}
                return missingPairRoots.contains(mapping.remoteID) && newPairs.contains(linked) &&
                  catalog.currentIDs.contains(mapping.sourceID) &&
                  !snapshot.operations.contains {$0.target.remoteID == mapping.remoteID}
            },by:\.remoteID)
            var resolvedPairs = Set<String>()
            for id in rootsToRecheck.keys.sorted() {
                let remote = try await api.asset(id)
                guard remote.id == id, remote.ownerID == catalog.scope.ownerID, remote.isInternal,
                      rootsToRecheck[id]!.allSatisfy({$0.checksum == remote.checksum && $0.livePhotoVideoID == remote.livePhotoVideoID}) else {
                    throw DeletionSafetyError.remoteMismatch
                }
                if !remote.isTrashed {resolvedPairs.insert(id)}
            }
            catalog.conflicts.removeAll {resolvedPairs.contains($0)}
            let latestContext = try await api.context()
            guard latestContext.ownerID == catalog.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
            // Retry waits start when this batch actually finishes. A slow iCloud export
            // must not shorten the following backoff interval.
            let completedAt = max(now, Date())
            if !lookups.isEmpty && shouldRetry {
                matching.retryCursor = pending.isEmpty ? 0 : (matching.retryCursor + lookups.count) % pending.count
                if automaticRetryDue {
                    matching.nextAttemptAt = completedAt.addingTimeInterval(matching.retryDelay)
                    matching.retryDelay = min(matching.retryDelay * 2, ForwardMatchingState.maximumRetryDelay)
                }
            }
            let mappedKeys = Set(catalog.mappings.map {ForwardResourceFingerprint.Key(sourceID:$0.sourceID,role:$0.role,checksum:$0.checksum)})
            let checkedKeys = Set(matching.lookupCompletedKeys ?? []).union(lookups.map(\.key)).subtracting(mappedKeys)
            matching.lookupCompletedKeys = checkedKeys.sorted {
                if $0.sourceID != $1.sourceID {return $0.sourceID < $1.sourceID}
                if $0.role != $1.role {return $0.role < $1.role}
                return $0.checksum < $1.checksum
            }
            catalog.matching = matching
            if matching.initialBuildCompletedAt == nil,
               !catalog.currentIDs.contains(where:{matching.needsIndex($0)}),matching.unattempted(in:catalog).isEmpty {
                matching.initialBuildCompletedAt = completedAt
            }
            matching.lastCompletedAt = completedAt
            catalog.matching = matching
            if matching.unmatched(in: catalog).isEmpty { matching.nextAttemptAt = nil; matching.retryDelay = 300 }
            catalog.matching = matching
            catalog.automaticallyManageVerifiedMatches()
            try await safety.saveCatalog(catalog)
            return catalog.matching!
        } catch {
            if error as? DeletionSafetyError == .matchingSourceChanged {
                if automaticReplanning {
                    do {try await safety.deferAutomaticPlanForSourceChange()} catch {await recordFailure(error, stage:"关联检查");throw error}
                    throw DeletionSafetyError.automaticPlanSuperseded
                }
                do {try await safety.deferMatchingForSourceChange()}
                catch {await recordFailure(error, stage:"关联检查");throw error}
            } else {await recordFailure(error, stage:"关联检查")}
            throw error
        }
    }

    @discardableResult
    func recoverReadOnlyMatchingIfPossible(retryPendingNow: Bool = false) async throws -> Bool {
        let before = await safety.snapshot()
        guard before.canRecoverReadOnlyMatching, let reason = before.pausedReason, let scope = before.scope else {return false}
        _ = try await synchronizeMatching(allowHashing:false,retryPendingNow:retryPendingNow)
        try Task.checkCancellation()
        try await safety.completeReadOnlyMatchingRecovery(expectedReason:reason,expectedScope:scope)
        return true
    }

    func adoptMatches(expectedIDs: Set<String>? = nil) async throws {
        guard !busy else { throw DeletionSafetyError.busy }
        guard var catalog = await safety.snapshot().catalog else { throw DeletionSafetyError.disabled }
        if let expectedIDs {
            guard Set(catalog.mappings.filter { !$0.managed && !$0.keptByUser }.map(\.id)) == expectedIDs else { throw DeletionSafetyError.stalePlan }
        }
        catalog.adoptMatches(); try await safety.saveCatalog(catalog)
    }

    func keepConflicts(expectedIDs: Set<String>? = nil) async throws {
        guard !busy else { throw DeletionSafetyError.busy }
        guard var catalog = await safety.snapshot().catalog else { throw DeletionSafetyError.disabled }
        if let expectedIDs { guard Set(catalog.conflicts) == expectedIDs else { throw DeletionSafetyError.stalePlan } }
        catalog.keepConflicts(); try await safety.saveCatalog(catalog)
    }

    func preview(onlyRelevantRemotes: Bool = false, automaticReplanning:Bool = false) async throws -> ForwardSyncPreview {
        try await requireRunning()
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do { return try await buildPreview(onlyRelevantRemotes: onlyRelevantRemotes, auditHistory: !automaticReplanning) }
        catch {
            if automaticReplanning, error as? DeletionSafetyError == .matchingSourceChanged {
                do {try await safety.deferAutomaticPlanForSourceChange()} catch {await recordFailure(error, stage:"删除预检");throw error}
                throw DeletionSafetyError.automaticPlanSuperseded
            }
            await recordFailure(error, stage:"删除预检");throw error
        }
    }

    /// Does not write to Photos or Immich. Subsequent automatic work may run only after
    /// this checked acknowledgement succeeds; bulk warnings still require exact-plan approval.
    func resumeDeletion() async throws -> ForwardSyncPreview {
        try TestEnvironmentBoundary.requireWritesAllowed()
        try await requireRunning()
        guard !busy else { throw DeletionSafetyError.busy }
        let state = await safety.snapshot()
        guard state.pausedReason != nil else { throw DeletionSafetyError.paused }
        guard state.plan?.reasons.isEmpty != false else { throw DeletionSafetyError.approvalRequired }
        guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
        busy = true; defer { busy = false }
        do { return try await buildPreview(onlyRelevantRemotes: true, resuming: true) }
        catch { await recordFailure(error, stage:"继续删除检查"); throw error }
    }

    private func buildPreview(onlyRelevantRemotes: Bool, resuming: Bool = false, auditHistory: Bool = true) async throws -> ForwardSyncPreview {
        let state = await safety.snapshot()
        guard var catalog = state.catalog else { throw DeletionSafetyError.disabled }
        if resuming {
            guard state.pausedReason != nil else { throw DeletionSafetyError.paused }
            guard state.plan?.reasons.isEmpty != false else { throw DeletionSafetyError.approvalRequired }
            guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
        }
        let context = try await api.context()
        guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
        let inventory: ForwardInventory
        if onlyRelevantRemotes, !resuming,
           !catalog.token.isEmpty, !catalog.currentIDs.isEmpty,
           let signatures = catalog.matching?.observedSignatures,
           Set(signatures.keys) == catalog.currentIDs {
            inventory = try await photos.matchingInventory(
                since: catalog.token,
                knownIDs: catalog.currentIDs,
                signatures: signatures
            )
        } else {
            inventory = try await photos.inventory(since: catalog.token)
        }
        try catalog.applyInventory(ids: inventory.ids, deletedIDs: inventory.deletedIDs, token: inventory.token, now: Date())
        catalog.matching?.observedSignatures = inventory.signatures
        catalog.automaticallyManageVerifiedMatches()
        let auditHistory = auditHistory || (catalog.lastHistoricalRemoteAuditAt.map {Date().timeIntervalSince($0) >= ForwardMatchingState.auditInterval} ?? true)
        let relevant: Set<String>? = onlyRelevantRemotes ? catalog.relevantRemoteIDs(operations:state.operations, includeHistory:auditHistory) : nil
        if auditHistory {catalog.lastHistoricalRemoteAuditAt = Date()}
        var remotes: [String: ForwardRemoteAsset] = [:]
        var missing:[ForwardMissingRemote] = []
        for id in (relevant ?? Set(catalog.mappings.map(\.remoteID)).subtracting(catalog.archivedRemoteIDs)).sorted() {
            do {remotes[id] = try await api.asset(id)}
            catch let error as ForwardImmichError {
                guard error.assetID == id, let candidate = catalog.missingRemoteCandidate(id,operations:state.operations,accessAmbiguous:error.accessAmbiguous) else {throw DeletionSafetyError.remoteMismatch}
                missing.append(candidate)
            }
        }
        if !missing.isEmpty {
            let ids = Set(missing.map(\.remoteID))
            catalog.missingRemoteAssets = (catalog.missingRemoteAssets ?? []).filter {!ids.contains($0.remoteID)} + missing
            try await safety.saveCatalog(catalog)
            throw DeletionSafetyError.remoteAssetMissing
        }
        catalog.missingRemoteAssets?.removeAll {remotes[$0.remoteID] != nil}
        let actions = try catalog.plan(remotes: remotes, operations: state.operations, consideredRemoteIDs: relevant)
        if resuming {
            let after = try await photos.matchingInventory(since: inventory.token, knownIDs: inventory.ids, signatures: inventory.signatures)
            guard after.ids == inventory.ids, after.signatures == inventory.signatures else { throw DeletionSafetyError.matchingSourceChanged }
            try Task.checkCancellation()
        } else { try await safety.saveCatalog(catalog) }
        let observation = DeletionObservation(scope: catalog.scope, observedAt: Date(), baselineCount: catalog.baselineCount,
          currentCount: inventory.ids.count, targets: actions.trash, fullyAuthorized: true, libraryAvailable: true,
          scanComplete: true, hasDeletionEvidence: true, trashEnabled: true, trashDays: context.trashDays, errors: [],
          previousCount: catalog.previousCount, recentDeletedCount: catalog.recentDeletedCount, sourceDeletionEvents: catalog.deletionEvents)
        let limits = try (state.deletionSettings ?? ForwardDeletionSettings()).limits()
        let plan: DeletionPlan
        if resuming {
            plan = try await safety.resumeDeletion(catalog: catalog, observation: observation, restoreTargets: actions.restore, expectedRevision: state.revision)
        } else { plan = try await safety.preview(observation, limits: limits, restoreTargets: actions.restore) }
        return ForwardSyncPreview(plan: plan, restores: actions.restore, catalog: catalog)
    }

    /// Called after the existing upload pipeline finishes. Dedup matches still require adoption;
    /// only positively-created assets become managed automatically after explicit enrollment.
    func recordUploads(_ events: [ForwardUploadEvent]) async throws {
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            guard var catalog = await safety.snapshot().catalog else { return }
            let context = try await api.context()
            guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
            let inventory = try await photos.inventory(since: catalog.token)
            try catalog.applyInventory(ids: inventory.ids, deletedIDs: inventory.deletedIDs, token: inventory.token, now: Date())
            for event in events {
                let remote = try await api.asset(event.remoteID)
                guard remote.ownerID == catalog.scope.ownerID, remote.isInternal,
                      event.checksum == remote.checksum else { throw DeletionSafetyError.remoteMismatch }
                // PHAsset identifiers are opaque; never split them at the first colon.
                let suffixes = ["pairedVideo", "video", "edited", "adjustments"]
                let references = [(event.deviceAssetID, "original")] + suffixes.compactMap { role -> (String, String)? in
                    let suffix = ":" + role
                    return event.deviceAssetID.hasSuffix(suffix) ? (String(event.deviceAssetID.dropLast(suffix.count)), role) : nil
                }
                let matches = references.filter { inventory.ids.contains($0.0) }
                guard matches.count == 1 else { throw DeletionSafetyError.unsafeObservation }
                let (sourceID, role) = matches[0]
                try catalog.merge([ForwardResourceMapping(sourceID: sourceID, role: role, remoteID: remote.id,
                  checksum: remote.checksum, livePhotoVideoID: remote.livePhotoVideoID, managed: event.created && !remote.isTrashed, originalFilename: event.filename)])
            }
            try await safety.saveCatalog(catalog)
        } catch { await recordFailure(error, stage:"上传结果关联"); throw error }
    }

    func apply(planID: UUID, automaticReplanning:Bool = false) async throws {
        try await requireRunning()
        if automaticReplanning, let plan = await safety.snapshot().plan,
           plan.id == planID, plan.reasons.isEmpty, Date() >= plan.expiresAt {
            try await safety.deferAutomaticPlanForSourceChange()
            throw DeletionSafetyError.automaticPlanSuperseded
        }
        try await safety.requireActivePlan(planID)
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            let state = await safety.snapshot()
            guard let plan = state.plan, plan.id == planID, var catalog = state.catalog else { throw DeletionSafetyError.stalePlan }
            guard plan.scope == catalog.scope else { throw DeletionSafetyError.scopeChanged }
            let relevant = catalog.relevantRemoteIDs(operations:state.operations, includeHistory: !automaticReplanning)
            var remotes: [String: ForwardRemoteAsset] = [:]
            for id in relevant.sorted() { remotes[id] = try await api.asset(id) }
            let actions = try catalog.plan(remotes: remotes, operations: state.operations, consideredRemoteIDs:relevant)
            guard actions.restore.sorted(by: { $0.remoteID < $1.remoteID }) == plan.restoreTargets,
                  actions.trash.sorted(by: { $0.remoteID < $1.remoteID }) == plan.targets else {
                ForwardSyncTrace.record("stale.remote_actions: automatic=\(automaticReplanning), trash=\(actions.trash.count)/\(plan.targets.count), restore=\(actions.restore.count)/\(plan.restoreTargets.count)")
                throw DeletionSafetyError.stalePlan
            }
            try await safety.refreshCatalogForPlan(catalog, planID: plan.id)
            let backend = ForwardDeletionBackend(photos: photos, api: api, catalog: catalog, targets: plan.targets,automaticReplanning:automaticReplanning)
            if !actions.restore.isEmpty { try await safety.restore(actions.restore, backend: backend, planID: planID,automaticReplanning:automaticReplanning) }
            try await safety.execute(planID: planID, backend: backend,automaticReplanning:automaticReplanning)
        } catch { await recordFailure(error, stage:"删除或恢复执行"); throw error }
    }

    /// Shared by GUI and CLI manual checks. Starting work now never acknowledges a safety pause.
    func continueMatching(allowHashing: Bool = true) async throws {
        let state = await safety.snapshot()
        if state.enabled, state.pausedReason == nil {
            try await automaticRun(allowHashing:allowHashing,matchingRequested:true)
        } else if try await !recoverReadOnlyMatchingIfPossible(retryPendingNow:true) {
            _ = try await synchronizeMatching(allowHashing:allowHashing,retryPendingNow:true)
        }
    }

    /// Acknowledge only the exact reviewed, previously confirmed trash records. No remote writes.
    func archiveMissingRemotes(expectedIDs:Set<String>) async throws {
        try TestEnvironmentBoundary.requireWritesAllowed()
        try await requireRunning()
        guard !busy else {throw DeletionSafetyError.busy}
        busy = true;defer {busy = false}
        do {
            let state = await safety.snapshot()
            guard let catalog = state.catalog, let missing = catalog.missingRemoteAssets, !missing.isEmpty,
                  Set(missing.map(\.id)) == expectedIDs,
                  state.pausedReason == DeletionSafetyError.remoteAssetMissing.localizedDescription else {throw DeletionSafetyError.stalePlan}
            guard !state.operations.contains(where:{$0.status == .requested || $0.status == .restoreRequested}) else {throw DeletionSafetyError.uncertainOperation}
            let context = try await api.context()
            guard api.serverIdentity == catalog.scope.server, context.ownerID == catalog.scope.ownerID else {throw DeletionSafetyError.scopeChanged}
            for item in missing {
                guard catalog.missingRemoteCandidate(item.remoteID,operations:state.operations,accessAmbiguous:item.accessAmbiguous == true)?.id == item.id else {throw DeletionSafetyError.stalePlan}
                do {_ = try await api.asset(item.remoteID);throw DeletionSafetyError.remoteMismatch}
                catch let error as ForwardImmichError {guard error.assetID == item.remoteID, !error.accessAmbiguous || item.accessAmbiguous == true else {throw DeletionSafetyError.remoteMismatch}}
                if item.rootID != item.remoteID {
                    do {_ = try await api.asset(item.rootID);throw DeletionSafetyError.remoteMismatch}
                    catch let error as ForwardImmichError {guard error.assetID == item.rootID, !error.accessAmbiguous || item.accessAmbiguous == true else {throw DeletionSafetyError.remoteMismatch}}
                }
            }
            let inventory = try await photos.matchingInventory(since:catalog.token,knownIDs:catalog.currentIDs,signatures:catalog.matching?.observedSignatures ?? [:])
            guard inventory.ids == catalog.currentIDs, inventory.signatures == catalog.matching?.observedSignatures else {throw DeletionSafetyError.matchingSourceChanged}
            let after = try await api.context()
            guard after.ownerID == catalog.scope.ownerID else {throw DeletionSafetyError.scopeChanged}
            try Task.checkCancellation()
            try await safety.archiveMissingRemotes(expectedRevision:state.revision,candidates:missing)
        } catch {await recordFailure(error, stage:"历史资源核验");throw error}
    }

    func automaticRun(allowHashing: Bool = true, matchingRequested: Bool = false) async throws {
        guard !busy else { return }
        let state = await safety.snapshot()
        guard state.effectiveServiceMode == .running, state.pausedReason == nil else { return }
        if matchingRequested || state.catalog?.matching?.enabled == true {
            _ = try await synchronizeMatching(allowHashing: allowHashing,retryPendingNow:matchingRequested,automaticReplanning:state.enabled)
            // plan() still blocks deletes while any active source needs indexing.
            // Restoring our own verified trash does not require hashing unrelated new photos.
        }
        guard state.enabled else { return }
        let preview = try await preview(onlyRelevantRemotes: true,automaticReplanning:true)
        guard preview.plan.reasons.isEmpty, !preview.plan.targets.isEmpty || !preview.restores.isEmpty else { return }
        try await apply(planID: preview.plan.id,automaticReplanning:true)
    }
}

struct ForwardUploadEvent: Sendable {
    let deviceAssetID: String
    let remoteID: String
    let checksum: String
    let created: Bool
    var filename: String? = nil
}

final class ForwardUploadCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ForwardUploadEvent] = []
    private var failed = false
    func record(_ event: ForwardUploadEvent) { lock.lock(); defer { lock.unlock() }; events.append(event) }
    func observeErrorMessage(_ message: String) { if message.hasPrefix("ERROR") { recordFailure() } }
    func recordFailure() { lock.lock(); defer { lock.unlock() }; failed = true }
    func hasFailures() -> Bool { lock.lock(); defer { lock.unlock() }; return failed }
    func snapshot() -> [ForwardUploadEvent] { lock.lock(); defer { lock.unlock() }; return events }
}

/// PhotoKit's synchronous fetch/export work runs away from the UI. Cancellation must explicitly
/// reach the detached worker, otherwise stopping a large iCloud match would leave it downloading.
func runForwardPhotoRead<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let worker = Task.detached(priority:.utility) {
        do {
            let value = try await operation();try Task.checkCancellation();return value
        } catch {
            if Task.isCancelled {throw CancellationError()}
            throw error
        }
    }
    return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
}
