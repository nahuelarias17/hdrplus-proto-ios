import CoreLocation
import Photos
import UIKit

enum PhotoSaver {
    /// Prefijos del nombre de archivo (pref_prefix / pref_vid_prefix de AGC).
    /// Vacío = el nombre que pone iOS.
    nonisolated(unsafe) static var photoPrefix = ""
    nonisolated(unsafe) static var videoPrefix = ""

    /// prefijo + fecha y hora, como GCam (AGC_20261206_193512).
    private static func fileName(_ prefix: String, _ ext: String) -> String? {
        guard !prefix.isEmpty else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)\(f.string(from: Date())).\(ext)"
    }

    /// Guarda la foto; con `rawDNG` agrega también el RAW del frame base (opción
    /// "Guardar RAW + JPEG" de GCam) como recurso alternativo del mismo asset.
    static func saveImage(_ data: Data, rawDNG: Data? = nil, location: CLLocation? = nil, ext: String = "HEIC",
                          completion: @escaping (Result<Void, Error>) -> Void) {
        save(completion: completion) { request in
            request.location = location
            let photo = PHAssetResourceCreationOptions()
            photo.originalFilename = fileName(photoPrefix, ext)
            request.addResource(with: .photo, data: data, options: photo)
            if let rawDNG {
                let o = PHAssetResourceCreationOptions()
                o.uniformTypeIdentifier = "com.adobe.raw-image"
                o.originalFilename = fileName(photoPrefix, "DNG")
                request.addResource(with: .alternatePhoto, data: rawDNG, options: o)
            }
        }
    }

    static func saveHEIC(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        saveImage(data, completion: completion)
    }

    static func saveVideo(_ url: URL, location: CLLocation? = nil,
                          completion: @escaping (Result<Void, Error>) -> Void) {
        save(completion: { result in
            try? FileManager.default.removeItem(at: url)
            completion(result)
        }) { request in
            request.location = location
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            options.originalFilename = fileName(videoPrefix, "MOV")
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

    /// Abre la galería: Google Fotos si está instalada; si no, Fotos de Apple.
    @MainActor
    static func openGallery() {
        let app = UIApplication.shared
        if let g = URL(string: "googlephotos://"), app.canOpenURL(g) {
            app.open(g)
        } else if let p = URL(string: "photos-redirect://") {
            app.open(p)
        }
    }
}

/// Ubicación para etiquetar fotos y videos (opción "Guardar ubicación").
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var last: CLLocation?

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        last = nil
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        last = locations.last
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
