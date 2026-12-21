# tbdataexporter

A small command-line tool that exports time-series (telemetry) data from a
[ThingsBoard](https://thingsboard.io) server as CSV files.

## What is this?

The ThingsBoard **Community Edition** has no easy way to export time-series data
as CSV. `tbdataexporter` fills that gap. It logs in to your ThingsBoard instance
through the REST API, downloads the telemetry of a device for a date range and
writes it to a CSV file.

It uses my Swift library **[TBRESTClientLib](https://github.com/JoooHannesk/tbrestclientlib)**
for all communication with the ThingsBoard REST API
([documentation](https://tbrestclientlib.kinzig-developer-docs.com/documentation/tbrestclientlib)).

## Building

This is a macOS command-line tool written in Swift. Its dependencies
([TBRESTClientLib](https://github.com/JoooHannesk/tbrestclientlib) and
[swift-argument-parser](https://github.com/apple/swift-argument-parser)) are
fetched by the Swift Package Manager. Open `tbdataexporter.xcodeproj` in Xcode and
build it, or build from the terminal:

```bash
xcodebuild -project tbdataexporter.xcodeproj -scheme tbdataexporter -configuration Release
```

## Settings file (`tbconfig.json`)

The login data is read from a file named `tbconfig.json`. The tool looks for it in
this order:

1. next to the `tbdataexporter` binary
2. in the current working directory
3. (debug builds only) in the source folder `tbdataexporter/`, so that running from Xcode works

The file holds three keys:

| Key        | Description                                                                 |
|------------|-----------------------------------------------------------------------------|
| `host`     | Base URL of the ThingsBoard server, **without** a trailing slash or API path |
| `username` | Login name (e-mail) of a ThingsBoard user                                   |
| `password` | Password of that user                                                       |

A template is in [`tbdataexporter/tbconfig.json.sample`](tbdataexporter/tbconfig.json.sample).
Copy it to `tbconfig.json` and fill it in. `tbconfig.json` is listed in `.gitignore`,
so your credentials are not committed.

**Example: self-hosted server on the default port**

```json
{
    "host": "http://192.168.1.50:8080",
    "username": "tenant@thingsboard.org",
    "password": "tenant"
}
```

**Example: server behind HTTPS with its own domain**

```json
{
    "host": "https://iot.example.com",
    "username": "jane.doe@example.com",
    "password": "my-secret-password"
}
```

> The account must be able to read the tenant's devices (normally a *tenant administrator*),
> because the device list is read with the tenant devices endpoint.

## Usage

```
tbdataexporter --list-devices
tbdataexporter --request-telemetry --device <name> --from <yyyy-MM-dd> --to <yyyy-MM-dd> --for-keys <key1,key2,...>
```

Pass exactly one of `--list-devices` or `--request-telemetry`. Run
`tbdataexporter --help` to see all options.

### List devices

Prints the name of every device of the tenant, one per line. Use these names
with `--device`.

```bash
./tbdataexporter --list-devices
```

```
Weather Station Garden
Heating Controller
Power Meter Basement
```

### Export telemetry as CSV

```bash
./tbdataexporter --request-telemetry --device "Weather Station Garden" --from 2026-11-01 --to 2026-11-30 --for-keys temperature,humidity
```

| Option         | Description                                                                 |
|----------------|-----------------------------------------------------------------------------|
| `--device`     | Exact device name, as printed by `--list-devices` (quote names with spaces) |
| `--from`       | Start date, `yyyy-MM-dd`, local time, inclusive (from 00:00)                |
| `--to`         | End date, `yyyy-MM-dd`, local time, inclusive (until the end of that day)   |
| `--for-keys`   | Comma-separated list of telemetry keys, e.g. `temperature,humidity`         |

The CSV file is written to the **current working directory** and named
`<device>_<from>_<to>.csv`, e.g. `Weather Station Garden_2026-11-01_2026-11-30.csv`.
The tool then prints the path and the number of data points for each key:

```
Wrote /Users/jane/exports/Weather Station Garden_2026-11-01_2026-11-30.csv
  temperature: 4320 datapoints
  humidity: 4318 datapoints
```

### CSV format

- One row per unique timestamp, sorted in ascending order. The first column is
  `timestamp` (ISO 8601 in UTC, with milliseconds), followed by one column per key
  in the order given to `--for-keys`.
- If a key has no value at a timestamp, its cell is left empty.
- The raw values are exported; no aggregation is applied.

```csv
timestamp,temperature,humidity
2026-11-01T00:00:12.345Z,7.4,88
2026-11-01T00:10:12.112Z,7.3,89
2026-11-01T00:20:11.987Z,,89
```

On errors (bad config, failed login, unknown device, invalid dates, …) the tool
prints a message to stderr and exits with code 1.
