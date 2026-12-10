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
        // Fotos rechaza (3300) el par HEIC procesado + DNG del sensor como una sola foto:
        // por eso "Guardar RAW" nunca dejaba el RAW (caía al JPEG sin RAW). Si pasa, se
        // guarda el HEIC solo y el DNG como otra foto aparte en la galería.
        let completion: (Result<Void, Error>) -> Void = { result in
            guard case .failure(let e) = result, let rawDNG, (e as NSError).code == 3300 else {
                completion(result); return
            }
            ShotLog.write("RAW: Fotos no acepta HEIC+DNG juntos (3300); se guardan por separado")
            saveImage(data, location: location, ext: ext) { photo in
                guard case .success = photo else { completion(photo); return }
                save(completion: { raw in
                    if case .failure(let e2) = raw {
                        ShotLog.write("RAW: no se pudo guardar el DNG aparte (\((e2 as NSError).domain) \((e2 as NSError).code))")
                    }
                    completion(.success(()))
                }) { request in
                    request.location = location
                    let o = PHAssetResourceCreationOptions()
                    o.uniformTypeIdentifier = "com.adobe.raw-image"
                    o.originalFilename = fileName(photoPrefix, "DNG")
                    request.addResource(with: .photo, data: rawDNG, options: o)
                }
            }
        }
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

    /// Retrato editable, como guarda el Retrato la cámara de Apple: el recurso original es la
    /// foto nítida con la disparidad y el matte adentro, y el desenfoque de iCam va como
    /// edición (ajuste + versión editada). Fotos muestra el desenfoque; "Revertir" vuelve a la
    /// nítida, y las apps que leen la profundidad pueden rehacer el foco y la apertura.
    /// Si Fotos no acepta el conjunto, se guarda la foto desenfocada sola (no se pierde nada).
    static func savePortrait(original: Data, rendered: Data, aperture: String, rawDNG: Data? = nil,
                             location: CLLocation? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        let info: [String: Any] = ["apertura": aperture, "app": "iCam", "version": 1]
        let adjustment: [String: Any] = [
            "adjustmentFormatIdentifier": (Bundle.main.bundleIdentifier ?? "icam") + ".portrait",
            "adjustmentFormatVersion": "1.0",
            "adjustmentBaseVersion": 0,
            "adjustmentEditorBundleID": Bundle.main.bundleIdentifier ?? "icam",
            "adjustmentTimestamp": Date(),
            "adjustmentData": (try? JSONSerialization.data(withJSONObject: info)) ?? Data(),
        ]
        // Si Fotos ya rechazó el Retrato editable en este equipo, no se reintenta: cada intento
        // es una escritura de más en Fotos antes de guardar la desenfocada.
        if UserDefaults.standard.bool(forKey: editableRejectedKey) {
            saveImage(rendered, rawDNG: rawDNG, location: location, completion: completion)
            return
        }
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: adjustment, format: .xml, options: 0) else {
            saveImage(rendered, rawDNG: rawDNG, location: location, completion: completion)
            return
        }
        save(completion: { result in
            if case .failure(let e) = result {
                ShotLog.write("RETRATO editable rechazado por Fotos (\((e as NSError).domain) \((e as NSError).code)): se guarda solo el desenfocado")
                if (e as NSError).code == 3300, rawDNG == nil { UserDefaults.standard.set(true, forKey: editableRejectedKey) }
                saveImage(rendered, rawDNG: rawDNG, location: location, completion: completion)
            } else {
                completion(result)
            }
        }) { request in
            request.location = location
            let photo = PHAssetResourceCreationOptions()
            photo.originalFilename = fileName(photoPrefix, "HEIC")
            request.addResource(with: .photo, data: original, options: photo)
            request.addResource(with: .adjustmentData, data: plist, options: nil)
            request.addResource(with: .fullSizePhoto, data: rendered, options: nil)
            if let rawDNG {
                let o = PHAssetResourceCreationOptions()
                o.uniformTypeIdentifier = "com.adobe.raw-image"
                o.originalFilename = fileName(photoPrefix, "DNG")
                request.addResource(with: .alternatePhoto, data: rawDNG, options: o)
            }
        }
    }

    private static let editableRejectedKey = "portrait.editableRejected"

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
            let t0 = Date()
            PHPhotoLibrary.shared().performChanges({
                build(PHAssetCreationRequest.forAsset())
            }, completionHandler: { ok, error in
                let dt = Date().timeIntervalSince(t0)
                if dt > 10 { ShotLog.write(String(format: "FOTOS tardó %.1f s en guardar", dt)) }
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
