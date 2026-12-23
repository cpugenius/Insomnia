import Darwin
import Foundation
import IOKit

/// One row of heat.csv: how hot the Mac is, how much power it draws and
/// what is using the CPU. A value that could not be read is an empty cell.
struct HeatSample: Equatable, Sendable {
    var time: Date
    var lidClosed: Bool
    var temperatures: HeatTemperatures
    var thermalState: ProcessInfo.ThermalState
    /// Whether macOS has Low Power Mode in force now, whoever set it. Not
    /// the journal's claim: Insomnia sets the mode for battery power only,
    /// so on a charger the claim can hold while the mode is off.
    var lowPowerMode: Bool
    var systemWatts: Double?
    var batteryPercent: Int?
    var pluggedIn: Bool
    var topCPU: [String]

    /// `session` is always yes: rows are only written during one. The column
    /// keeps the file readable next to rows written by other tools.
    static let header = "time,lid,session,chip_max_c,chip_avg_c,battery_c,ssd_c,thermal_state,low_power_mode,system_watts,battery_pct,plugged_in,top_cpu"

    func row(timeZone: TimeZone = .current) -> String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = timeZone
        stamp.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        func number(_ value: Double?) -> String {
            value.map { String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? ""
        }
        return [
            stamp.string(from: time),
            lidClosed ? "closed" : "open",
            "yes",
            number(temperatures.chipMax),
            number(temperatures.chipAverage),
            number(temperatures.battery),
            number(temperatures.ssd),
            PowerMonitor.name(thermalState),
            lowPowerMode ? "on" : "off",
            number(systemWatts),
            batteryPercent.map(String.init) ?? "",
            pluggedIn ? "Yes" : "No",
            "\"" + topCPU.joined(separator: "; ") + "\"",
        ].joined(separator: ",")
    }

    /// `ucomm` is the kernel's own name for the process. `comm` is not used,
    /// with or without `-c`: ps takes it from the arguments, so it can carry
    /// part of a command line, and command lines can hold passwords.
    static let psArguments = ["-Aro", "pcpu=,pid=,ucomm="]

    /// The kernel cuts process names to this many bytes.
    private static let kernelNameLimit = 16

    /// The busiest processes in `ps` output for `psArguments`, which is
    /// already sorted, as "name 12.3%". A name the kernel may have cut is
    /// completed from the executable's file name, when that starts the same.
    /// Characters that would break the quoted cell become spaces.
    static func topCPU(psOutput: String, count: Int = 5, executable: (pid_t) -> String? = { _ in nil }) -> [String] {
        psOutput.split(whereSeparator: \.isNewline).prefix(count).compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, Double(parts[0]) != nil, let pid = pid_t(parts[1]) else { return nil }
            var name = parts[2].trimmingCharacters(in: .whitespaces)
            if name.utf8.count >= kernelNameLimit - 1, let path = executable(pid) {
                let file = URL(fileURLWithPath: path).lastPathComponent
                if file.hasPrefix(name) { name = file }
            }
            name = String(name.map { "\",;".contains($0) ? " " : $0 }).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : "\(name) \(parts[0])%"
        }
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }
}

/// Degrees Celsius, nil for a sensor this Mac does not report.
struct HeatTemperatures: Equatable, Sendable {
    var chipMax: Double?
    var chipAverage: Double?
    var battery: Double?
    var ssd: Double?

    init(chipMax: Double? = nil, chipAverage: Double? = nil, battery: Double? = nil, ssd: Double? = nil) {
        self.chipMax = chipMax
        self.chipAverage = chipAverage
        self.battery = battery
        self.ssd = ssd
    }

    /// Groups raw sensors by the names Apple silicon Macs give them. Some
    /// sensors report values such as -9201 when they have none, so anything
    /// outside 0 to 150 is dropped.
    init(sensors: [(name: String, celsius: Double)]) {
        let real = sensors.filter { $0.celsius > 0 && $0.celsius < 150 }
        func values(_ prefix: String) -> [Double] { real.filter { $0.name.hasPrefix(prefix) }.map(\.celsius) }
        let chip = values("PMU tdie")
        self.init(
            chipMax: chip.max(),
            chipAverage: chip.isEmpty ? nil : chip.reduce(0, +) / Double(chip.count),
            battery: values("gas gauge battery").max(),
            ssd: values("NAND").max()
        )
    }
}

/// The temperature sensors, through IOKit's HID event system. The calls are
/// exported by IOKit but not in the SDK, so they are resolved by name and a
/// macOS without them leaves the temperatures empty.
enum HeatSensors {
    private typealias ClientCreate = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (CFTypeRef, UInt32, UnsafeRawPointer?, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias FloatValue = @convention(c) (CFTypeRef, Int32) -> Double

    /// kIOHIDEventTypeTemperature, and its level field.
    private static let temperatureEvent: UInt32 = 15
    private static let temperatureLevel: Int32 = 15 << 16

    static func read() -> [(name: String, celsius: Double)] {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return [] }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: type) }
        }
        guard let create = symbol("IOHIDEventSystemClientCreate", as: ClientCreate.self),
              let setMatching = symbol("IOHIDEventSystemClientSetMatching", as: SetMatching.self),
              let copyServices = symbol("IOHIDEventSystemClientCopyServices", as: CopyServices.self),
              let copyProperty = symbol("IOHIDServiceClientCopyProperty", as: CopyProperty.self),
              let copyEvent = symbol("IOHIDServiceClientCopyEvent", as: CopyEvent.self),
              let floatValue = symbol("IOHIDEventGetFloatValue", as: FloatValue.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return [] }
        // Apple's vendor page, temperature sensor usage.
        setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = copyServices(client)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        return services.compactMap { service in
            guard let name = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  let event = copyEvent(service, temperatureEvent, nil, 0)?.takeRetainedValue() else { return nil }
            return (name, floatValue(event, temperatureLevel))
        }
    }

    /// What the whole Mac draws, on battery or on a charger.
    static func systemWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        return watts(systemLoad: (telemetry?["SystemLoad"] as? NSNumber)?.int64Value)
    }

    /// `SystemLoad` is in milliwatts. The driver now and then reports a
    /// wrapped negative, and no Mac laptop draws 300 W.
    static func watts(systemLoad: Int64?) -> Double? {
        guard let systemLoad, systemLoad >= 0, systemLoad < 300_000 else { return nil }
        return Double(systemLoad) / 1000
    }
}

/// Adds a row to heat.csv when a session starts and every five minutes until
/// it ends, so heat with the lid closed can be looked at days later. Rows
/// are about 200 bytes and the file rotates like the other logs, so the two
/// files together hold at least two weeks of round-the-clock sessions.
@MainActor
final class HeatRecorder {
    /// What the app already knows; the rest is read off the main actor.
    struct Inputs: Sendable {
        var lidClosed: Bool
        var batteryPercent: Int?
        var pluggedIn: Bool
    }

    static let interval: TimeInterval = 300
    private static let leeway: DispatchTimeInterval = .seconds(15)

    private let file: URL
    private let inputs: @MainActor () -> Inputs
    private var timer: (any DispatchSourceTimer)?
    private var task: Task<Void, Never>?
    private var reportedFailure = false

    init(file: URL, inputs: @escaping @MainActor () -> Inputs) {
        self.file = file
        self.inputs = inputs
    }

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: Self.interval, leeway: Self.leeway)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        task?.cancel()
        task = nil
    }

    private func tick() {
        let inputs = inputs()
        task = Task { [weak self] in
            let sample = await Self.sample(inputs)
            guard !Task.isCancelled else { return }
            self?.record(sample)
        }
    }

    func record(_ sample: HeatSample, maxBytes: UInt64 = OwnerOnly.maxLogBytes) {
        do {
            try OwnerOnly.appendToLog(sample.row() + "\n", at: file, header: HeatSample.header + "\n", maxBytes: maxBytes)
        } catch {
            // Once: a disk that refuses the file refuses it every time.
            guard !reportedFailure else { return }
            reportedFailure = true
            Log.error("heat.csv: \(error.localizedDescription)")
        }
    }

    nonisolated static func sample(_ inputs: Inputs) async -> HeatSample {
        let ps = try? await Shell.run("/bin/ps", HeatSample.psArguments, timeout: 5)
        let process = ProcessInfo.processInfo
        return HeatSample(
            time: Date(),
            lidClosed: inputs.lidClosed,
            temperatures: HeatTemperatures(sensors: HeatSensors.read()),
            thermalState: process.thermalState,
            lowPowerMode: process.isLowPowerModeEnabled,
            systemWatts: HeatSensors.systemWatts(),
            batteryPercent: inputs.batteryPercent,
            pluggedIn: inputs.pluggedIn,
            topCPU: HeatSample.topCPU(psOutput: ps?.stdout ?? "", executable: HeatSample.executablePath)
        )
    }
}
