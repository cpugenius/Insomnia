import XCTest
@testable import Insomnia

final class HeatRecorderTests: XCTestCase {
    private func sample(_ change: (inout HeatSample) -> Void = { _ in }) -> HeatSample {
        var s = HeatSample(
            time: Date(timeIntervalSince1970: 1_798_000_000),
            lidClosed: true,
            temperatures: HeatTemperatures(chipMax: 48.04, chipAverage: 41.5, battery: 31.5, ssd: 33),
            thermalState: .fair,
            lowPowerMode: true,
            systemWatts: 4.51,
            batteryPercent: 76,
            pluggedIn: false,
            topCPU: ["WindowServer 22.0%", "Mail 8.1%"]
        )
        change(&s)
        return s
    }

    func testRowHasEveryColumnInHeaderOrder() throws {
        let row = sample().row(timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: -6 * 3600)))
        XCTAssertEqual(row, "2026-12-22T22:26:40-0600,closed,yes,48.0,41.5,31.5,33.0,fair,on,4.5,76,No,\"WindowServer 22.0%; Mail 8.1%\"")
        XCTAssertEqual(row.split(separator: ",").count, HeatSample.header.split(separator: ",").count)
    }

    func testUnreadValuesAreEmptyCells() throws {
        let row = sample {
            $0.temperatures = HeatTemperatures()
            $0.systemWatts = nil
            $0.batteryPercent = nil
            $0.topCPU = []
        }.row(timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0)))
        XCTAssertEqual(row, "2026-12-23T04:26:40+0000,closed,yes,,,,,fair,on,,,No,\"\"")
    }

    func testTopCPUKeepsTheFirstFiveAndCompletesCutNames() {
        let ps = """
         38.0   468 WindowServer
          9.5  2359 T3 Code (Beta) H
          3.0    12 odd,"name;x
          nonsense
          2.0    77 spotlightknowled
          1.0    78 c
        """
        let paths: [pid_t: String] = [
            468: "/elsewhere/not used for a short name",
            2359: "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta) Helper (Renderer)",
            77: "/opt/versions/2.1.3",
        ]
        XCTAssertEqual(HeatSample.topCPU(psOutput: ps, executable: { paths[$0] }), [
            "WindowServer 38.0%", "T3 Code (Beta) Helper (Renderer) 9.5%", "odd  name x 3.0%", "spotlightknowled 2.0%",
        ])
        XCTAssertEqual(HeatSample.topCPU(psOutput: ""), [])
    }

    /// A secret on a command line must not reach the log: the real ps, with
    /// the arguments the recorder uses, never prints it.
    func testProcessArgumentsAreNotRead() async throws {
        let secret = "SECRET-\(UUID().uuidString)"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        // argv[0] itself carries the secret, as for a program that sets its title.
        child.arguments = ["-c", "exec -a '/x/y --token=\(secret)' /bin/sleep 30"]
        try child.run()
        defer { child.terminate() }
        try await Task.sleep(for: .milliseconds(300))

        let everything = try await Shell.run("/bin/ps", ["-p", "\(child.processIdentifier)", "-o", "args="], timeout: 5)
        XCTAssertTrue(everything.stdout.contains(secret), "the child is running under that name")
        let read = try await Shell.run("/bin/ps", HeatSample.psArguments, timeout: 5)
        XCTAssertTrue(read.stdout.contains(" \(child.processIdentifier) "), "the child is in the list")
        XCTAssertFalse(read.stdout.contains(secret))
    }

    func testTemperaturesGroupSensorsAndDropPlaceholders() {
        let t = HeatTemperatures(sensors: [
            ("PMU tdie1", 40), ("PMU tdie2", 50), ("PMU tdie3", -9201.1), ("PMU tdev1", 90),
            ("gas gauge battery", 26), ("gas gauge battery", 26.3), ("NAND CH0 temp", 33), ("PMU tcal", 51.8),
        ])
        XCTAssertEqual(t, HeatTemperatures(chipMax: 50, chipAverage: 45, battery: 26.3, ssd: 33))
        XCTAssertEqual(HeatTemperatures(sensors: []), HeatTemperatures())
    }

    func testWattsRejectWrappedReadings() {
        XCTAssertEqual(HeatSensors.watts(systemLoad: 2878), 2.878)
        XCTAssertNil(HeatSensors.watts(systemLoad: -19_609))
        XCTAssertNil(HeatSensors.watts(systemLoad: 4_294_947_000))
        XCTAssertNil(HeatSensors.watts(systemLoad: nil))
    }

    @MainActor
    func testEveryFileStartsWithOneHeaderIncludingAfterRotation() throws {
        let home = TempHome()
        defer { home.destroy() }
        let file = home.paths.heatLog
        let recorder = HeatRecorder(file: file) { .init(lidClosed: false, batteryPercent: nil, pluggedIn: true) }
        func lines(_ url: URL) throws -> [String] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        recorder.record(sample())
        recorder.record(sample())
        XCTAssertEqual(try lines(file), [HeatSample.header, sample().row(), sample().row()])

        recorder.record(sample(), maxBytes: 10)
        XCTAssertEqual(try lines(file), [HeatSample.header, sample().row()])
        XCTAssertEqual(try lines(OwnerOnly.rotated(file)).count, 3)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
    }

    @MainActor
    func testStartWritesTheFirstRowAtOnce() async throws {
        let home = TempHome()
        defer { home.destroy() }
        let recorder = HeatRecorder(file: home.paths.heatLog) { .init(lidClosed: true, batteryPercent: 55, pluggedIn: false) }
        recorder.start()
        defer { recorder.stop() }

        var text = ""
        for _ in 0..<100 {
            text = (try? String(contentsOf: home.paths.heatLog, encoding: .utf8)) ?? ""
            if text.split(separator: "\n").count == 2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let rows = text.split(separator: "\n")
        XCTAssertEqual(rows.count, 2, text)
        XCTAssertTrue(rows.last?.contains(",closed,yes,") == true, text)
        XCTAssertTrue(rows.last?.contains(",55,No,") == true, text)
    }
}
