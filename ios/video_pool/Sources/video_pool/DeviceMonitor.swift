import Flutter
import Foundation
import UIKit

/// Monitors device thermal state, available memory, battery level, and
/// low-power mode. Streams periodic status updates to the Dart side via
/// a Flutter EventChannel.
class DeviceMonitor: NSObject, FlutterStreamHandler {
    private var eventSink: FlutterEventSink?
    private var thermalObserver: NSObjectProtocol?
    private var lowPowerObserver: NSObjectProtocol?
    private var memoryWarningObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var statusTimer: Timer?

    /// Whether monitoring is active. `startMonitoring` is idempotent.
    private(set) var isMonitoring = false

    /// Whether this monitor turned battery monitoring on (and so may turn it
    /// off again without breaking other code in the app that relies on it).
    private(set) var enabledBatteryMonitoring = false

    /// Last memory pressure reported by the system (0 normal, 1 warning,
    /// 2 critical) and when it was reported. Decays after `pressureDecay`.
    private var memoryPressureLevel = 0
    private var memoryPressureAt = Date.distantPast
    private let pressureDecay: TimeInterval = 30

    /// Interval between periodic status updates (seconds).
    private let updateInterval: TimeInterval = 2.0

    // MARK: - FlutterStreamHandler

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        startMonitoring()
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        stopMonitoring()
        eventSink = nil
        return nil
    }

    // MARK: - Monitoring

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        // Enable battery monitoring only if nobody else already did.
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
            enabledBatteryMonitoring = true
        }

        // Observe thermal state changes
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sendStatusUpdate()
        }

        // Observe low-power mode changes
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sendStatusUpdate()
        }

        // System memory pressure, as reported by the kernel.
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self = self, let event = source?.data else { return }
            if event.contains(.critical) {
                self.recordPressure(2)
            } else if event.contains(.warning) {
                self.recordPressure(1)
            } else {
                self.memoryPressureLevel = 0
            }
            self.sendStatusUpdate()
        }
        source.resume()
        memoryPressureSource = source

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recordPressure(2)
            self?.sendStatusUpdate()
        }

        // Periodic timer for memory and battery updates
        statusTimer = Timer.scheduledTimer(withTimeInterval: updateInterval, repeats: true) { [weak self] _ in
            self?.sendStatusUpdate()
        }

        // Send initial status immediately
        sendStatusUpdate()
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false

        statusTimer?.invalidate()
        statusTimer = nil

        memoryPressureSource?.cancel()
        memoryPressureSource = nil

        for observer in [thermalObserver, lowPowerObserver, memoryWarningObserver] {
            if let observer = observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        thermalObserver = nil
        lowPowerObserver = nil
        memoryWarningObserver = nil

        if enabledBatteryMonitoring {
            UIDevice.current.isBatteryMonitoringEnabled = false
            enabledBatteryMonitoring = false
        }
    }

    private func recordPressure(_ level: Int) {
        memoryPressureLevel = max(currentPressure(), level)
        memoryPressureAt = Date()
    }

    private func currentPressure() -> Int {
        if memoryPressureLevel > 0 &&
            Date().timeIntervalSince(memoryPressureAt) >= pressureDecay {
            memoryPressureLevel = 0
        }
        return memoryPressureLevel
    }

    // MARK: - Status

    private func sendStatusUpdate() {
        guard let sink = eventSink else { return }

        let status: [String: Any] = [
            "thermalLevel": mapThermalState(ProcessInfo.processInfo.thermalState),
            "availableMemoryBytes": getAvailableMemory(),
            "memoryPressureLevel": mapMemoryPressure(),
            "batteryLevel": getBatteryLevel(),
            "isLowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
        ]

        sink(status)
    }

    // MARK: - Thermal Mapping

    /// Maps iOS thermal state to the ThermalLevel enum index on the Dart side.
    /// .nominal → 0, .fair → 1, .serious → 2, .critical → 3
    private func mapThermalState(_ state: ProcessInfo.ThermalState) -> Int {
        switch state {
        case .nominal:
            return 0
        case .fair:
            return 1
        case .serious:
            return 2
        case .critical:
            return 3
        @unknown default:
            return 0
        }
    }

    // MARK: - Memory

    /// Returns available memory in bytes using os_proc_available_memory (iOS 13+).
    private func getAvailableMemory() -> Int {
        return Int(os_proc_available_memory())
    }

    /// Current memory pressure as a MemoryPressureLevel index
    /// (0 = normal, 1 = warning, 2 = critical), from the system's memory
    /// pressure source and memory warnings; decays to normal after 30 s
    /// without a new signal.
    private func mapMemoryPressure() -> Int {
        return currentPressure()
    }

    // MARK: - Battery

    /// Returns battery level as 0.0–1.0, defaulting to 1.0 when unknown.
    private func getBatteryLevel() -> Double {
        let level = UIDevice.current.batteryLevel
        // batteryLevel is -1.0 when monitoring is disabled or on simulator
        return level >= 0 ? Double(level) : 1.0
    }
}
