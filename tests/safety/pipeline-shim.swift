
func __safetyPipeline(options: ImmichUploadOptions, client: ImmichClient, file: URL, ids: [String], capture: ForwardUploadCapture) throws {
    let pipeline = ImmichUploadPipeline(immich: options, client: client, progress: { event in if case .message(let message) = event { capture.observeErrorMessage(message) } },
      shouldCancel: { false }, failedUploadsDir: nil, onResourcePersisted: { source, remote, checksum, created, filename in
        capture.record(ForwardUploadEvent(deviceAssetID: source, remoteID: remote, checksum: checksum, created: created, filename: filename))
      })
    defer { pipeline.finishAndWait() }
    for id in ids {
        _ = try pipeline.enqueue(fileURL:file,deleteAfterUpload:nil,deviceAssetId:id,filename:"synthetic.jpg",
          fileCreatedAt:Date(),fileModifiedAt:Date(),durationSeconds:nil,isFavorite:false,livePhotoVideoId:nil,
          metadata:[],awaitResult:true)
    }
}
