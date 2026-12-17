import Foundation
import AVFoundation
import UIKit
import Vision

final class CameraAudioModule: NSObject, HardwareModule, AVCapturePhotoCaptureDelegate {
    let namespace = "camera"
    let methods = [
        "torch",
        "capture",
        "ocr",
        "scan_barcodes",
        "speak",
        "record_audio"
    ]

    private let synthesizer = AVSpeechSynthesizer()
    private var captureSession: AVCaptureSession?
    private var photoOutput: AVCapturePhotoOutput?
    private var photoContinuation: CheckedContinuation<Data, Error>?
    private var audioRecorder: AVAudioRecorder?

    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "torch":
            let on = params["on"] as? Bool ?? true
            let level = Float(max(0.01, min(1.0, params["level"] as? Double ?? 0.8)))
            return try setTorch(on: on, level: level)

        case "capture":
            let positionStr = (params["position"] as? String ?? "back").lowercased()
            let maxWidth = CGFloat(params["max_width"] as? Double ?? 1024.0)
            let quality = CGFloat(max(0.1, min(1.0, params["quality"] as? Double ?? 0.72)))
            let jpeg = try await capturePhotoData(position: positionStr == "front" ? .front : .back, maxWidth: maxWidth, quality: quality)
            return [
                "mimeType": "image/jpeg",
                "bytes": jpeg.count,
                "base64": jpeg.base64EncodedString()
            ]

        case "ocr":
            let imageData: Data
            if let b64 = params["image_base64"] as? String, let decoded = Data(base64Encoded: b64) {
                imageData = decoded
            } else {
                let positionStr = (params["position"] as? String ?? "back").lowercased()
                imageData = try await capturePhotoData(position: positionStr == "front" ? .front : .back, maxWidth: 1600, quality: 0.85)
            }
            return try runOCR(on: imageData)

        case "scan_barcodes":
            let imageData: Data
            if let b64 = params["image_base64"] as? String, let decoded = Data(base64Encoded: b64) {
                imageData = decoded
            } else {
                let positionStr = (params["position"] as? String ?? "back").lowercased()
                imageData = try await capturePhotoData(position: positionStr == "front" ? .front : .back, maxWidth: 1600, quality: 0.85)
            }
            return try runBarcodeScan(on: imageData)

        case "speak":
            guard let text = params["text"] as? String, !text.isEmpty else {
                throw BridgeError.invalidParams("Missing text")
            }
            let rate = Float(params["rate"] as? Double ?? Double(AVSpeechUtteranceDefaultSpeechRate))
            let pitch = Float(params["pitch"] as? Double ?? 1.0)
            let language = params["language"] as? String ?? "en-US"
            await MainActor.run {
                let utterance = AVSpeechUtterance(string: text)
                utterance.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(AVSpeechUtteranceMaximumSpeechRate, rate))
                utterance.pitchMultiplier = max(0.5, min(2.0, pitch))
                utterance.voice = AVSpeechSynthesisVoice(language: language)
                self.synthesizer.speak(utterance)
            }
            return ["speaking": true, "characters": text.count]

        case "record_audio":
            let duration = max(0.5, min(30.0, params["duration"] as? Double ?? 4.0))
            return try await recordAudio(duration: duration)

        default:
            throw BridgeError.unknownMethod("camera.\(method)")
        }
    }

    private func setTorch(on: Bool, level: Float) throws -> [String: Any] {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
            throw BridgeError.unavailable("Torch unavailable on this device")
        }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if on {
            try device.setTorchModeOn(level: level)
        } else {
            device.torchMode = .off
        }
        return ["torchOn": on, "level": on ? Double(level) : 0.0]
    }

    private func capturePhotoData(position: AVCaptureDevice.Position, maxWidth: CGFloat, quality: CGFloat) async throws -> Data {
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        guard granted else {
            throw BridgeError.permissionDenied("Camera permission denied")
        }

        let rawData: Data = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let session = AVCaptureSession()
                session.sessionPreset = .photo

                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                    ?? AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      session.canAddInput(input) else {
                    cont.resume(throwing: BridgeError.unavailable("Camera device unavailable"))
                    return
                }
                let output = AVCapturePhotoOutput()
                guard session.canAddOutput(output) else {
                    cont.resume(throwing: BridgeError.unavailable("Cannot configure photo output"))
                    return
                }
                session.addInput(input)
                session.addOutput(output)
                self.captureSession = session
                self.photoOutput = output
                self.photoContinuation = cont
                session.startRunning()

                // Brief warmup so auto-exposure settles
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.45) {
                    let settings = AVCapturePhotoSettings()
                    output.capturePhoto(with: settings, delegate: self)
                }
            }
        }

        guard let img = UIImage(data: rawData) else {
            return rawData
        }
        let resized = Self.resizeImage(img, maxWidth: maxWidth)
        return resized.jpegData(compressionQuality: quality) ?? rawData
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        captureSession?.stopRunning()
        captureSession = nil
        photoOutput = nil
        let cont = photoContinuation
        photoContinuation = nil

        if let error = error {
            cont?.resume(throwing: error)
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            cont?.resume(throwing: BridgeError.executionFailed("Empty photo data"))
            return
        }
        cont?.resume(returning: data)
    }

    private func runOCR(on data: Data) throws -> [String: Any] {
        let handler = VNImageRequestHandler(data: data, options: [:])
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try handler.perform([request])
        let observations = request.results ?? []
        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        return [
            "text": lines.joined(separator: "\n"),
            "lines": lines,
            "count": lines.count
        ]
    }

    private func runBarcodeScan(on data: Data) throws -> [String: Any] {
        let handler = VNImageRequestHandler(data: data, options: [:])
        let request = VNDetectBarcodesRequest()
        try handler.perform([request])
        let results: [[String: Any]] = (request.results ?? []).map { obs in
            [
                "symbology": obs.symbology.rawValue,
                "payload": obs.payloadStringValue ?? ""
            ]
        }
        return ["barcodes": results, "count": results.count]
    }

    private func recordAudio(duration: Double) async throws -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let allowed: Bool
        if #available(iOS 17.0, *) {
            allowed = await AVAudioApplication.requestRecordPermission()
        } else {
            allowed = await withCheckedContinuation { cont in
                session.requestRecordPermission { ok in cont.resume(returning: ok) }
            }
        }
        guard allowed else {
            throw BridgeError.permissionDenied("Microphone permission denied")
        }

        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omni_rec_\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 22050,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        self.audioRecorder = recorder
        recorder.record()
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        recorder.stop()
        self.audioRecorder = nil

        let data = try Data(contentsOf: url)
        try? FileManager.default.removeItem(at: url)
        return [
            "mimeType": "audio/mp4",
            "durationSeconds": duration,
            "bytes": data.count,
            "base64": data.base64EncodedString()
        ]
    }

    private static func resizeImage(_ image: UIImage, maxWidth: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > maxWidth, size.width > 0 else { return image }
        let ratio = maxWidth / size.width
        let newSize = CGSize(width: maxWidth, height: size.height * ratio)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
