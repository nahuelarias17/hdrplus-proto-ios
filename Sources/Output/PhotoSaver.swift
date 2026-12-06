import Photos

enum PhotoSaver {
    static func saveHEIC(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(.failure(NSError(domain: "HDRPlusProto", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "Sin permiso para guardar en Fotos"])))
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            }, completionHandler: { ok, error in
                if ok { completion(.success(())) }
                else { completion(.failure(error ?? NSError(domain: "HDRPlusProto", code: 2))) }
            })
        }
    }
}
