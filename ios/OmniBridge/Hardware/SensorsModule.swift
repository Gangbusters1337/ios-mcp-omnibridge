import Foundation
import CoreMotion
import CoreLocation

final class SensorsModule: NSObject, HardwareModule, CLLocationManagerDelegate {
    let namespace = "sensors"
    let methods = [
        "motion_snapshot",
        "barometer",
        "pedometer",
        "location",
        "heading",
        "background_location"
    ]

    private let motionManager = CMMotionManager()
    private let altimeter = CMAltimeter()
    private let pedometer = CMPedometer()
    private let locationManager = CLLocationManager()

    private var locationContinuations: [CheckedContinuation<CLLocation, Error>] = []
    private var headingContinuations: [CheckedContinuation<CLHeading, Error>] = []
    private var lastLocation: CLLocation?
    private var lastHeading: CLHeading?
    private var backgroundLocationActive = false

    override init() {
        super.init()
        DispatchQueue.main.async {
            self.locationManager.delegate = self
            self.locationManager.desiredAccuracy = kCLLocationAccuracyBest
        }
    }

    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "motion_snapshot":
            return try await sampleDeviceMotion()
        case "barometer":
            return try await sampleBarometer()
        case "pedometer":
            let hours = params["hours"] as? Double ?? 24.0
            return try await queryPedometer(hours: hours)
        case "location":
            let loc = try await fetchLocation()
            return [
                "latitude": loc.coordinate.latitude,
                "longitude": loc.coordinate.longitude,
                "altitude": loc.altitude,
                "horizontalAccuracy": loc.horizontalAccuracy,
                "verticalAccuracy": loc.verticalAccuracy,
                "speed": loc.speed,
                "course": loc.course,
                "timestamp": ISO8601DateFormatter().string(from: loc.timestamp)
            ]
        case "heading":
            let h = try await fetchHeading()
            return [
                "magneticHeading": h.magneticHeading,
                "trueHeading": h.trueHeading,
                "headingAccuracy": h.headingAccuracy,
                "x": h.x,
                "y": h.y,
                "z": h.z
            ]
        case "background_location":
            let enabled = params["enabled"] as? Bool ?? !backgroundLocationActive
            await MainActor.run {
                if enabled {
                    self.locationManager.requestAlwaysAuthorization()
                    self.locationManager.allowsBackgroundLocationUpdates = true
                    self.locationManager.pausesLocationUpdatesAutomatically = false
                    self.locationManager.startUpdatingLocation()
                    self.backgroundLocationActive = true
                } else {
                    self.locationManager.stopUpdatingLocation()
                    self.locationManager.allowsBackgroundLocationUpdates = false
                    self.backgroundLocationActive = false
                }
            }
            return ["backgroundLocationEnabled": backgroundLocationActive]
        default:
            throw BridgeError.unknownMethod("sensors.\(method)")
        }
    }

    private func sampleDeviceMotion() async throws -> [String: Any] {
        guard motionManager.isDeviceMotionAvailable else {
            throw BridgeError.unavailable("Device motion unavailable on this hardware")
        }
        return try await withCheckedThrowingContinuation { cont in
            let queue = OperationQueue()
            var resumed = false
            motionManager.deviceMotionUpdateInterval = 0.05
            motionManager.startDeviceMotionUpdates(using: .xMagneticNorthZVertical, to: queue) { [weak self] data, error in
                guard !resumed else { return }
                resumed = true
                self?.motionManager.stopDeviceMotionUpdates()
                if let error = error {
                    cont.resume(throwing: error)
                    return
                }
                guard let m = data else {
                    cont.resume(throwing: BridgeError.executionFailed("No motion sample"))
                    return
                }
                cont.resume(returning: [
                    "attitude": [
                        "pitch": m.attitude.pitch,
                        "roll": m.attitude.roll,
                        "yaw": m.attitude.yaw
                    ],
                    "gravity": [
                        "x": m.gravity.x,
                        "y": m.gravity.y,
                        "z": m.gravity.z
                    ],
                    "userAcceleration": [
                        "x": m.userAcceleration.x,
                        "y": m.userAcceleration.y,
                        "z": m.userAcceleration.z
                    ],
                    "rotationRate": [
                        "x": m.rotationRate.x,
                        "y": m.rotationRate.y,
                        "z": m.rotationRate.z
                    ],
                    "magneticField": [
                        "x": m.magneticField.field.x,
                        "y": m.magneticField.field.y,
                        "z": m.magneticField.field.z,
                        "accuracy": m.magneticField.accuracy.rawValue
                    ]
                ])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard !resumed else { return }
                resumed = true
                self?.motionManager.stopDeviceMotionUpdates()
                cont.resume(throwing: BridgeError.executionFailed("Timed out reading motion sensor"))
            }
        }
    }

    private func sampleBarometer() async throws -> [String: Any] {
        guard CMAltimeter.isRelativeAltitudeAvailable() else {
            throw BridgeError.unavailable("Barometer/Altimeter unavailable")
        }
        return try await withCheckedThrowingContinuation { cont in
            let queue = OperationQueue()
            var resumed = false
            altimeter.startRelativeAltitudeUpdates(to: queue) { [weak self] data, error in
                guard !resumed else { return }
                resumed = true
                self?.altimeter.stopRelativeAltitudeUpdates()
                if let error = error {
                    cont.resume(throwing: error)
                    return
                }
                guard let d = data else {
                    cont.resume(throwing: BridgeError.executionFailed("No barometer data"))
                    return
                }
                cont.resume(returning: [
                    "pressureKPa": d.pressure.doubleValue,
                    "relativeAltitudeMeters": d.relativeAltitude.doubleValue
                ])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard !resumed else { return }
                resumed = true
                self?.altimeter.stopRelativeAltitudeUpdates()
                cont.resume(throwing: BridgeError.executionFailed("Timed out reading barometer"))
            }
        }
    }

    private func queryPedometer(hours: Double) async throws -> [String: Any] {
        guard CMPedometer.isStepCountingAvailable() else {
            throw BridgeError.unavailable("Pedometer unavailable")
        }
        let end = Date()
        let start = end.addingTimeInterval(-max(0.1, hours) * 3600.0)
        return try await withCheckedThrowingContinuation { cont in
            pedometer.queryPedometerData(from: start, to: end) { data, error in
                if let error = error {
                    cont.resume(throwing: error)
                    return
                }
                guard let d = data else {
                    cont.resume(throwing: BridgeError.executionFailed("No pedometer data"))
                    return
                }
                cont.resume(returning: [
                    "steps": d.numberOfSteps.intValue,
                    "distanceMeters": d.distance?.doubleValue ?? 0,
                    "floorsAscended": d.floorsAscended?.intValue ?? 0,
                    "floorsDescended": d.floorsDescended?.intValue ?? 0,
                    "hoursQueried": hours
                ])
            }
        }
    }

    private func fetchLocation() async throws -> CLLocation {
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.main.async {
                let status = self.locationManager.authorizationStatus
                if status == .denied || status == .restricted {
                    cont.resume(throwing: BridgeError.permissionDenied("Location permission denied"))
                    return
                }
                self.locationContinuations.append(cont)
                if status == .notDetermined {
                    self.locationManager.requestWhenInUseAuthorization()
                }
                self.locationManager.requestLocation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) {
                    if !self.locationContinuations.isEmpty {
                        let waiting = self.locationContinuations
                        self.locationContinuations.removeAll()
                        if let cached = self.lastLocation {
                            waiting.forEach { $0.resume(returning: cached) }
                        } else {
                            waiting.forEach { $0.resume(throwing: BridgeError.executionFailed("Location timeout")) }
                        }
                    }
                }
            }
        }
    }

    private func fetchHeading() async throws -> CLHeading {
        guard CLLocationManager.headingAvailable() else {
            throw BridgeError.unavailable("Compass heading unavailable")
        }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.main.async {
                self.headingContinuations.append(cont)
                self.locationManager.startUpdatingHeading()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                    if !self.headingContinuations.isEmpty {
                        let waiting = self.headingContinuations
                        self.headingContinuations.removeAll()
                        self.locationManager.stopUpdatingHeading()
                        if let cached = self.lastHeading {
                            waiting.forEach { $0.resume(returning: cached) }
                        } else {
                            waiting.forEach { $0.resume(throwing: BridgeError.executionFailed("Heading timeout")) }
                        }
                    }
                }
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            if !locationContinuations.isEmpty {
                manager.requestLocation()
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        lastLocation = latest
        let waiting = locationContinuations
        locationContinuations.removeAll()
        waiting.forEach { $0.resume(returning: latest) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let waiting = locationContinuations
        locationContinuations.removeAll()
        waiting.forEach { $0.resume(throwing: error) }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        lastHeading = newHeading
        let waiting = headingContinuations
        headingContinuations.removeAll()
        manager.stopUpdatingHeading()
        waiting.forEach { $0.resume(returning: newHeading) }
    }
}
