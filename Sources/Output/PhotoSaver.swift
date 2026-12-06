import Photos

enum PhotoSaver {
    static func saveHEIC(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        save(completion: completion) { request in
            request.addResource(with: .photo, data: data, options: nil)
        }
    }

    static func saveVideo(_ url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        save(completion: { result in
            try? FileManager.default.removeItem(at: url)
            completion(result)
        }) { request in
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            request.addResource(with: .video, fileURL: url, options: options)
        }
    }

    private static func save(completion: @escaping (Result<Void, Error>) -> Void,
                             _ build: @escaping (PHAssetCreationRequest) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(.failure(NSError(domain: "HDRPlusProto", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "Sin permiso para guardar en Fotos"])))
                return
            }
            PHPhotoLibrary.shared().performChanges({
                build(PHAssetCreationRequest.forAsset())
            }, completionHandler: { ok, error in
                if ok { completion(.success(())) }
                else { completion(.failure(error ?? NSError(domain: "HDRPlusProto", code: 2))) }
            })
        }
    }
}
