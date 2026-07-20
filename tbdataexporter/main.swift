//
//  main.swift
//  tbdataexporter
//
//  Created by Johannes Kinzig on 20.07.26.
//
//  Simple CLI to export timeseries data from a ThingsBoard CE instance as CSV.
//  Login data is read from tbconfig.json located next to the binary.
//

import Foundation
import ArgumentParser
import TBRESTClientLib

// MARK: - Helpers

/// Print an error message to stderr and terminate with exit code 1.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
    exit(1)
}

/// Block until the semaphore is signalled by a response handler; the library only calls
/// response handlers on success, errors are routed to the registered error handlers (which exit).
func awaitResponse(_ semaphore: DispatchSemaphore, operation: String, timeout: TimeInterval = 120) {
    if semaphore.wait(timeout: .now() + timeout) == .timedOut {
        fail("Timed out waiting for \(operation).")
    }
}

/// Escape a single CSV field (quote when it contains comma, quote or newline).
func csvEscape(_ field: String) -> String {
    if field.contains(",") || field.contains("\"") || field.contains("\n") {
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return field
}

/// Render a telemetry value as a string, regardless of its native datatype.
func csvValue(_ value: MplValueType) -> String {
    if let stringVal = value.stringVal { return stringVal }
    if let doubleVal = value.doubleVal { return String(doubleVal) }
    if let boolVal = value.boolVal { return String(boolVal) }
    return ""
}

// MARK: - Configuration

struct ExporterConfig: Codable {
    let host: String
    let username: String
    let password: String
}

// MARK: - Command

struct TbDataExporter: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tbdataexporter",
        abstract: "Export timeseries data from a ThingsBoard CE instance.",
        discussion: "Login data is read from tbconfig.json located next to the binary."
    )

    @Flag(help: "List all devices of the tenant by name.")
    var listDevices = false

    @Flag(help: "Download telemetry for a device and time range, stored as a CSV file.")
    var requestTelemetry = false

    @Option(help: "Device name (as shown by --list-devices).")
    var device: String?

    @Option(help: "Start date, format yyyy-MM-dd (local time, inclusive).")
    var from: String?

    @Option(help: "End date, format yyyy-MM-dd (local time, inclusive).")
    var to: String?

    @Option(help: "Comma-separated list of telemetry keys, e.g. temperature,humidity.")
    var forKeys: String?

    func validate() throws {
        guard listDevices != requestTelemetry else {
            throw ValidationError("Specify exactly one of --list-devices or --request-telemetry.")
        }
        if requestTelemetry {
            guard device != nil, from != nil, to != nil, forKeys != nil else {
                throw ValidationError("--request-telemetry requires --device, --from, --to and --for-keys.")
            }
        }
    }

    func run() throws {
        let client = Self.makeAuthenticatedClient(config: Self.loadConfig())
        if listDevices {
            Self.printDeviceList(client: client)
        } else {
            let keys = forKeys!.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !keys.isEmpty else { fail("--for-keys must contain at least one key.") }
            Self.exportTelemetry(client: client, deviceName: device!, fromDay: from!, toDay: to!, keys: keys)
        }
    }

    // MARK: Setup

    private static func loadConfig() -> ExporterConfig {
        // Look next to the binary first, then in the current working directory
        var candidates: [URL] = []
        if let executableURL = Bundle.main.executableURL {
            candidates.append(executableURL.deletingLastPathComponent().appendingPathComponent("tbconfig.json"))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tbconfig.json"))
        #if DEBUG
        // In debug builds (Cmd+R from Xcode) also look in the source folder containing main.swift
        candidates.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("tbconfig.json"))
        #endif

        guard let configURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            fail("No tbconfig.json found (looked in: \(candidates.map(\.path).joined(separator: ", "))). Expected JSON with keys host, username, password.")
        }
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(ExporterConfig.self, from: data) else {
            fail("Cannot parse \(configURL.path). Expected JSON with keys host, username, password.")
        }
        return config
    }

    private static func makeAuthenticatedClient(config: ExporterConfig) -> TBUserApiClient {
        guard let client = try? TBUserApiClient(baseUrlStr: config.host, username: config.username, password: config.password) else {
            fail("Cannot create ThingsBoard client. Check host, username and password in tbconfig.json.")
        }
        client.registerErrorHandler(apiErrorHandler: { apiError in
            fail("ThingsBoard API error (status \(apiError.status)): \(apiError.message)")
        }, systemErrorHandler: { systemError in
            fail("Request failed: \(systemError.localizedDescription)")
        })

        let semaphore = DispatchSemaphore(value: 0)
        do {
            try client.login { _ in semaphore.signal() }
        } catch {
            fail("Login failed: \(error.localizedDescription)")
        }
        awaitResponse(semaphore, operation: "login")
        return client
    }

    // MARK: --list-devices

    private static func printDeviceList(client: TBUserApiClient) {
        let semaphore = DispatchSemaphore(value: 0)
        var devices: [Device] = []
        client.getTenantDevices { page in
            devices = page.data ?? []
            semaphore.signal()
        }
        awaitResponse(semaphore, operation: "device list")
        for device in devices {
            print(device.name)
        }
    }

    // MARK: --request-telemetry

    private static func exportTelemetry(client: TBUserApiClient, deviceName: String, fromDay: String, toDay: String, keys: [String]) {
        // Resolve device name to its UUID
        let deviceSemaphore = DispatchSemaphore(value: 0)
        var resolvedDevice: Device?
        client.getTenantDevices(textSearch: deviceName) { page in
            resolvedDevice = (page.data ?? []).first { $0.name == deviceName }
            deviceSemaphore.signal()
        }
        awaitResponse(deviceSemaphore, operation: "device lookup")
        guard let device = resolvedDevice else {
            fail("Device '\(deviceName)' not found. Use --list-devices to see available device names.")
        }

        // Time range: full days, --to inclusive (endTs = start of the day after --to)
        let startDate = parseDay(fromDay, flag: "--from")
        let toDate = parseDay(toDay, flag: "--to")
        guard let endDate = Calendar.current.date(byAdding: .day, value: 1, to: toDate) else {
            fail("Cannot compute end of day for --to date.")
        }
        guard startDate < endDate else { fail("--from must not be after --to.") }
        let startTs = Int64(startDate.timeIntervalSince1970 * 1000)
        let endTs = Int64(endDate.timeIntervalSince1970 * 1000)

        // Fetch all datapoints in one request (no pagination; without an explicit
        // limit ThingsBoard would silently cap the result at 100 datapoints)
        let telemetrySemaphore = DispatchSemaphore(value: 0)
        var timeseries: [String: [TimeseriesResponse]] = [:]
        client.getTimeseries(for: .device, entityId: device.id.id, keys: keys,
                             startTs: startTs, endTs: endTs,
                             limit: 1_000_000, aggregation: .none, sortOrder: .ascending,
                             getValuesAsStrings: true) { response in
            timeseries = response
            telemetrySemaphore.signal()
        }
        awaitResponse(telemetrySemaphore, operation: "telemetry download", timeout: 600)

        // Merge per-key datapoints into wide rows: one row per unique timestamp
        var valuesByKey: [String: [Int: String]] = [:]
        var allTimestamps = Set<Int>()
        for key in keys {
            var valuesByTs: [Int: String] = [:]
            for point in timeseries[key] ?? [] {
                valuesByTs[point.ts] = csvValue(point.value)
                allTimestamps.insert(point.ts)
            }
            valuesByKey[key] = valuesByTs
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var csv = (["timestamp"] + keys).map(csvEscape).joined(separator: ",") + "\n"
        for ts in allTimestamps.sorted() {
            let timestamp = isoFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts) / 1000))
            let row = [timestamp] + keys.map { valuesByKey[$0]?[ts] ?? "" }
            csv += row.map(csvEscape).joined(separator: ",") + "\n"
        }

        let safeDeviceName = deviceName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let outputURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("\(safeDeviceName)_\(fromDay)_\(toDay).csv")
        do {
            try csv.write(to: outputURL, atomically: true, encoding: .utf8)
        } catch {
            fail("Cannot write CSV file at \(outputURL.path): \(error.localizedDescription)")
        }

        print("Wrote \(outputURL.path)")
        for key in keys {
            print("  \(key): \(timeseries[key]?.count ?? 0) datapoints")
        }
    }

    private static func parseDay(_ dayString: String, flag: String) -> Date {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        formatter.isLenient = false
        guard let date = formatter.date(from: dayString) else {
            fail("Invalid date for \(flag): '\(dayString)' (expected format yyyy-MM-dd).")
        }
        return date
    }
}

TbDataExporter.main()
