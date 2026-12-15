import Foundation
import Photos

/// Only invoked after the user explicitly enrolls the library. No authorization prompts or
/// changes to Photos are performed by this adapter; it contains no PhotoKit write APIs.
struct ForwardPhotoKitSource: ForwardPhotoSource {
    static func isBurstCompanion(hasBurstIdentifier: Bool, representsBurst: Bool, isSelected: Bool) -> Bool {
        hasBurstIdentifier && !representsBurst && !isSelected
    }

    func burstCompanionIDs(for sourceIDs: Set<String>) async throws -> Set<String> {
        guard !sourceIDs.isEmpty else {return []}
        try TestEnvironmentBoundary.requirePhotosAccount()
        return try await runForwardPhotoRead {
            guard PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized else {throw DeletionSafetyError.unsafeObservation}
            let options = PHFetchOptions();options.includeHiddenAssets = true;options.includeAllBurstAssets = true
            options.includeAssetSourceTypes = .typeUserLibrary
            let assets = PHAsset.fetchAssets(withLocalIdentifiers:sourceIDs.sorted(),options:options)
            var seen = Set<String>();var companions = Set<String>()
            assets.enumerateObjects { asset,_,stop in
                if Task.isCancelled {stop.pointee = true;return}
                seen.insert(asset.localIdentifier)
                if Self.isBurstCompanion(hasBurstIdentifier:asset.burstIdentifier != nil,representsBurst:asset.representsBurst,isSelected:asset.burstSelectionTypes.contains(.userPick)) {
                    companions.insert(asset.localIdentifier)
                }
            }
            try Task.checkCancellation()
            guard seen == sourceIDs, PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized else {throw DeletionSafetyError.matchingSourceChanged}
            return companions
        }
    }
    func diagnosticPhotoDetails(for sourceIDs: Set<String>) async throws -> [String:String] {
        guard PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized else {
            return Dictionary(uniqueKeysWithValues:sourceIDs.map {($0,"Apple Photos 当前未获完整访问权限")})
        }
        try TestEnvironmentBoundary.requirePhotosAccount()
        return try await runForwardPhotoRead {
            let options = PHFetchOptions();options.includeHiddenAssets = true;options.includeAllBurstAssets = true
            options.includeAssetSourceTypes = .typeUserLibrary
            let assets = PHAsset.fetchAssets(withLocalIdentifiers:sourceIDs.sorted(),options:options)
            var details = Dictionary(uniqueKeysWithValues:sourceIDs.map {($0,"Apple Photos 当前未返回此标识，需全量元数据审计")})
            assets.enumerateObjects { asset,_,stop in
                if Task.isCancelled {stop.pointee = true;return}
                let types = Set(PHAssetResource.assetResources(for:asset).map {String($0.type.rawValue)})
                details[asset.localIdentifier] = (asset.isHidden ? "Apple Photos 隐藏照片":"Apple Photos 非隐藏照片") +
                  (asset.burstIdentifier == nil ? "；非连拍" : asset.representsBurst ? "；连拍代表帧" : asset.burstSelectionTypes.contains(.userPick) ? "；连拍手动已选帧" : "；连拍未选附帧") + "；资源类型 " + types.sorted().joined(separator:",")
            }
            try Task.checkCancellation()
            return details
        }
    }
    static func pairedVideoResourceIndices(_ types: [PHAssetResourceType]) -> [Int] {
        types.indices.filter { [.pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo].contains(types[$0]) }
    }
    func inventory(since token: Data?) async throws -> ForwardInventory {
        try TestEnvironmentBoundary.requirePhotosAccount()
        return try await runForwardPhotoRead {
            guard #available(macOS 13, *), PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  PHPhotoLibrary.shared().unavailabilityReason == nil else { throw DeletionSafetyError.unsafeObservation }
            let library = PHPhotoLibrary.shared()
            let start = library.currentChangeToken
            var deleted: Set<String> = []
            if let token {
                guard let saved = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: token) else {
                    throw DeletionSafetyError.corruptState
                }
                let changes = try library.fetchPersistentChanges(since: saved)
                var failure: Error?
                changes.__enumerateChanges { change, stop in
                    do { deleted.formUnion(try change.changeDetails(for: .asset).deletedLocalIdentifiers) }
                    catch { failure = error; stop.pointee = true }
                }
                if let failure { throw failure }
            }
            let options = PHFetchOptions()
            options.includeHiddenAssets = true
            options.includeAllBurstAssets = true
            options.includeAssetSourceTypes = .typeUserLibrary
            let assets = PHAsset.fetchAssets(with: options)
            var ids: Set<String> = []
            var signatures: [String: String] = [:]
            assets.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                ids.insert(asset.localIdentifier)
                signatures[asset.localIdentifier] = Self.signature(asset)
            }
            try Task.checkCancellation()
            guard !ids.isEmpty, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  library.unavailabilityReason == nil else {
                throw DeletionSafetyError.unsafeObservation
            }
            guard start.isEqual(library.currentChangeToken) else {throw DeletionSafetyError.matchingSourceChanged}
            return ForwardInventory(ids: ids, deletedIDs: deleted,
              token: try NSKeyedArchiver.archivedData(withRootObject: start, requiringSecureCoding: true), signatures: signatures)
        }
    }

    private static func signature(_ asset: PHAsset) -> String {
        "\(asset.modificationDate?.timeIntervalSince1970 ?? 0)|\(asset.mediaType.rawValue)|\(asset.mediaSubtypes.rawValue)|\(asset.pixelWidth)x\(asset.pixelHeight)|\(asset.duration)|\(asset.hasAdjustments)"
    }

    func matchingInventory(since token: Data, knownIDs: Set<String>, signatures: [String: String]) async throws -> ForwardInventory {
        try TestEnvironmentBoundary.requirePhotosAccount()
        return try await runForwardPhotoRead {
            guard #available(macOS 13, *), PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  PHPhotoLibrary.shared().unavailabilityReason == nil else { throw DeletionSafetyError.unsafeObservation }
            guard !signatures.isEmpty else { return try await self.inventory(since: token) }
            guard let saved = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: token) else { throw DeletionSafetyError.corruptState }
            let library = PHPhotoLibrary.shared()
            let start = library.currentChangeToken
            let changes = try library.fetchPersistentChanges(since: saved)
            var changed: Set<String> = []; var deleted: Set<String> = []; var failure: Error?
            changes.__enumerateChanges { change, stop in
                do {
                    let details = try change.changeDetails(for: .asset)
                    changed.formUnion(details.insertedLocalIdentifiers)
                    changed.formUnion(details.updatedLocalIdentifiers)
                    deleted.formUnion(details.deletedLocalIdentifiers)
                } catch { failure = error; stop.pointee = true }
            }
            if let failure { throw failure }
            var ids = knownIDs; var updated = signatures
            ids.subtract(deleted)
            for id in deleted { updated.removeValue(forKey: id) }
            // An object can be deleted and restored within one history window. Fetch the
            // affected IDs to resolve their final state instead of trusting event ordering.
            let affected = changed.union(deleted)
            if !affected.isEmpty {
                let options = PHFetchOptions(); options.includeHiddenAssets = true; options.includeAllBurstAssets = true
                options.includeAssetSourceTypes = .typeUserLibrary
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: affected.sorted(), options: options)
                var returned: Set<String> = []
                assets.enumerateObjects { asset, _, stop in
                    if Task.isCancelled { stop.pointee = true; return }
                    returned.insert(asset.localIdentifier); ids.insert(asset.localIdentifier)
                    updated[asset.localIdentifier] = Self.signature(asset)
                }
                // An updated asset disappearing without a deletion record is an incomplete
                // observation, not permission to remove it from the known inventory.
                guard changed.intersection(knownIDs).subtracting(deleted).isSubset(of: returned) else { throw DeletionSafetyError.unsafeObservation }
                deleted.subtract(returned)
            }
            try Task.checkCancellation()
            guard !ids.isEmpty, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  library.unavailabilityReason == nil else { throw DeletionSafetyError.unsafeObservation }
            guard start.isEqual(library.currentChangeToken) else {throw DeletionSafetyError.matchingSourceChanged}
            return ForwardInventory(ids: ids, deletedIDs: deleted,
              token: try NSKeyedArchiver.archivedData(withRootObject: start, requiringSecureCoding: true), signatures: updated)
        }
    }

    func fingerprints(for sourceIDs:Set<String>,maximumConcurrentReads:Int) async throws -> [ForwardResourceFingerprint] {
        let groups = try await forwardConcurrentMap(sourceIDs.sorted(),limit:min(maximumConcurrentReads,ForwardMatchingState.hashConcurrency)) {id in
            try await self.fingerprints(for:[id])
        }
        return groups.flatMap {$0}
    }

    func fingerprints(for sourceIDs: Set<String>) async throws -> [ForwardResourceFingerprint] {
        try TestEnvironmentBoundary.requirePhotosAccount()
        return try await runForwardPhotoRead {
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw DeletionSafetyError.unsafeObservation }
            let options = PHFetchOptions()
            options.includeHiddenAssets = true; options.includeAllBurstAssets = true
            options.includeAssetSourceTypes = .typeUserLibrary
            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: sourceIDs.sorted(), options: options)
            var assets: [PHAsset] = []
            fetch.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }; assets.append(asset)
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("immibridge-match-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temp) }
            var fingerprints: [ForwardResourceFingerprint] = []
            for asset in assets {
                try Task.checkCancellation()
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw DeletionSafetyError.unsafeObservation }
                let resources = PHAssetResource.assetResources(for: asset)
                var selected: [(String, PHAssetResource)] = []
                if let still = resources.first(where: { $0.type == .photo }) ?? resources.first(where: { $0.type == .fullSizePhoto }) { selected.append(("original", still)) }
                if asset.hasAdjustments, resources.contains(where: { $0.type == .photo }),
                   let full = resources.first(where: { $0.type == .fullSizePhoto }) { selected.append(("fullSizePhoto", full)) }
                if let video = resources.first(where: { $0.type == .video }) ?? resources.first(where: { $0.type == .fullSizeVideo }) { selected.append(("video", video)) }
                for index in Self.pairedVideoResourceIndices(resources.map(\.type)) {
                    selected.append(("pairedVideo", resources[index]))
                }
                if asset.mediaType == .video, asset.hasAdjustments,
                   let edited = resources.first(where: { $0.type == .fullSizeVideo }) ?? resources.first(where: { $0.type == .video }) { selected.append(("edited", edited)) }
                for (role, resource) in selected {
                    let url = try exportResourceToTemp(resource, tempDir: temp, networkAccessAllowed: true,
                      timeoutSeconds: 60, iCloudTimeoutMultiplier: 4, retryConfiguration: .none, dryRun: false,
                      shouldStop: { Task.isCancelled })
                    do {
                        fingerprints.append(ForwardResourceFingerprint(sourceID: asset.localIdentifier, role: role, checksum: try sha1HexFile(url), originalFilename: resource.originalFilename))
                        try FileManager.default.removeItem(at: url)
                    } catch { try? FileManager.default.removeItem(at: url); throw error }
                }
                if asset.mediaType == .image, asset.hasAdjustments {
                    let edited = try exportEditedImageToTemp(asset: asset, tempDir: temp, networkAccessAllowed: true,
                      timeoutSeconds: 60, iCloudTimeoutMultiplier: 4, retryConfiguration: .none, dryRun: false,
                      shouldStop: { Task.isCancelled })
                    do {
                        fingerprints.append(ForwardResourceFingerprint(sourceID: asset.localIdentifier, role: "edited", checksum: try sha1HexFile(edited.tmpURL), originalFilename: "Edited " + (primaryOriginalFilename(from: resources) ?? asset.localIdentifier)))
                        try FileManager.default.removeItem(at: edited.tmpURL)
                    } catch { try? FileManager.default.removeItem(at: edited.tmpURL); throw error }
                }
            }
            return ForwardResourceFingerprint.unique(fingerprints)
        }
    }
}
