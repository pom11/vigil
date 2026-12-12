# Phase 0–1: foundation, device brain, CLI basics — implementation plan

Executed as one card per task on the `vigil` board; one DRAFT PR per card; the
reviewer merges. Steps use checkboxes.

**Goal:** a `vigil` binary that adds, probes, snapshots, diagnoses and discovers
Hikvision and Axis devices, with credentials in the Keychain and the lockout guard
proven.

**Architecture:** one SwiftPM package at the repo root. `VigilCore` holds models,
config, secrets, HTTP and Digest. `VigilHikvision` and `VigilAxis` implement
`DeviceDriver`. The `vigil` executable wires the commands. `VigilTestKit` provides
FakeCam for offline tests.

**Tech stack:** Swift 6.4 (strict concurrency), macOS 14+; IPCamKit 0.5.0 (exact;
linked from Phase 2 on, declared now); apple/swift-argument-parser 1.x; mattt/swift-toml;
Foundation XMLParser/JSONDecoder; Security; Network.

**Spec:** `docs/design/2026-12-12-vigil-design.md`

## Global constraints
- Bundle/service id `io.github.pom11.vigil`; config path
  `~/Library/Application Support/vigil/vigil.toml`, overridable with `VIGIL_CONFIG`;
  layouts in `layouts/<name>.toml` next to it.
- Device id: `^[a-z0-9][a-z0-9-]{0,31}$`. Camera reference: `<device>` (channel 1) or
  `<device>/<channel>`.
- Secrets never in config, logs, errors, test fixtures, or `--json` output.
- TEST-NET addresses only in tracked files (192.0.2.0/24, 198.51.100.0/24,
  203.0.113.0/24). Real device hosts live only in the local config; `scripts/check.sh`
  also fails if any `host` from the local config (when present) appears in tracked
  files or the PR diff.
- No automatic retry after an auth failure (lockout guard).
- HTTP timeouts: connect 5 s, request 15 s; the alertStream is exempt (Phase 3).
- Every command supports `--json` (stable keys, snake_case).

## Review focus
1. A device with a self-signed cert whose fingerprint later changes → hard error
   `tlsPinMismatch` naming both fingerprints; never a silent re-pin (Task 1.4).
2. An NVR where some channels are offline → `probe` lists them with
   `online = false`; one bad channel never fails the whole probe (Task 1.6).
3. Passwords with `"`, `:`, `\`, spaces, and non-ASCII → Digest still authenticates
   (Task 1.3).
4. ISAPI XML with and without the `xmlns` attribute, `version="1.0"` and `"2.0"` →
   the same parsed model (Task 1.5).
5. An unreachable host → a `timeout` error within 6 s and exit code 3, no hang
   (Task 1.4, surfaced by 1.9).
6. A NAT'd device with RTSP reachable and no HTTP API → `probe` succeeds in
   rtsp-only mode with gaps listed as empty; `doctor` warns `no HTTP API` instead of
   failing (Tasks 1.6b, 1.11).

---

## Phase 0 — Foundation

### Task 0.1: Package skeleton
**Files:** create `Package.swift`, `Sources/VigilCore/Vigil.swift`,
`Sources/vigil/Main.swift`, empty-target placeholders for `VigilHikvision`,
`VigilAxis`, `VigilStream`, `VigilDecode`, `VigilTerm`, `VigilTUI`, `VigilTestKit`;
`Tests/VigilCoreTests/VersionTests.swift`; `README.md`, `LICENSE` (MIT),
`.gitignore`.
**Produces:** `public enum Vigil { public static let version: String }` = `"0.0.1"`.
- [ ] Test `testVersionIsSemver`: `Vigil.version` matches `^\d+\.\d+\.\d+$`.
- [ ] Implement; dependencies declared: IPCamKit `exact: "0.5.0"`,
      swift-argument-parser `from: "1.5.0"`, swift-toml (latest tag, `upToNextMinor`).
- [ ] Verify `swift build` rc 0; `swift run vigil --version` prints `vigil 0.0.1`;
      `swift test` green.
- [ ] Commit `chore: package skeleton`.

### Task 0.2: CI + hygiene gate
**Files:** create `.github/workflows/ci.yml`, `scripts/check.sh`, `scripts/hygiene.sh`,
`scripts/tests/hygiene_test.sh`.
- [ ] `hygiene_test.sh` builds a temp git repo with fixtures and asserts
      `hygiene.sh` exits 1 for each of: an address in each RFC 1918 private range
      (10/8, 172.16/12, 192.168/16), one forbidden trailer class, a second
      forbidden trailer class, and a PEM private-key header. (The exact trailer
      strings are named only in the gate's rule table — naming them here would
      violate the gate itself.) It exits 0 for 192.0.2.10, 198.51.100.7 and
      203.0.113.200. The test **assembles the forbidden strings at runtime** (string
      concatenation), so the gate never trips on its own test file.
- [ ] Implement `hygiene.sh` over `git ls-files` plus `git log --format=%B` of the
      PR range.
- [ ] `scripts/check.sh` (the **battery**, one command for workers, the orchestrator
      and CI): runs build, test, hygiene, the diff scrub against `origin/main`, and (from
      Phase 2) the test-stream smoke when `VIGIL_STREAM_SMOKE=1`. It prints a table
      `step | rc | detail` (test count, warning count) and exits non-zero if any step
      fails. `--quick` skips tests.
- [ ] `ci.yml` jobs `build-test` (macOS runner, select Xcode 27, runs
      `scripts/check.sh`) and `hygiene`, on `pull_request` and `push: main`.
- [ ] Verify: the PR shows both checks green. Commit `ci: build-test + hygiene gate`.

### Task 0.3: FakeCam (Digest + lockout counter)
**Files:** create `Sources/VigilTestKit/FakeCam.swift`,
`Sources/VigilTestKit/FakeDigest.swift`; test
`Tests/VigilTestKitTests/FakeCamTests.swift`.
**Produces:** `public final class FakeCam: Sendable` with
`init(username: String, password: String, algorithm: FakeDigestAlgorithm = .md5)`,
`func start() async throws -> URL` (http://127.0.0.1:<ephemeral>),
`func stop()`, `func route(_ method: String, _ path: String, status: Int = 200, contentType: String, body: Data)`,
`var failedAuthCount: Int { get }`, `var requests: [RecordedRequest] { get }`.
`public enum FakeDigestAlgorithm: String, Sendable { case md5 = "MD5", sha256 = "SHA-256" }`.
FakeCam verifies Digest with its **own** small implementation and does not import
VigilCore, so it is an independent oracle for Task 1.3.
- [ ] Tests: `testUnauthenticatedGets401WithChallenge` (`WWW-Authenticate` starts with
      `Digest `, has `realm`, `nonce`, `qop="auth"`, `algorithm=MD5`);
      `testCorrectDigestGets200` (hand-built header in the test);
      `testWrongPasswordIncrementsFailedAuthCount` (== 1 after one bad request).
- [ ] Implement on `NWListener`, HTTP/1.1, one request per connection.
- [ ] Commit `test: FakeCam with Digest and lockout counter`.

### Task 0.4: RTSP test source
**Files:** create `scripts/teststream.sh`, `CONTRIBUTING.md`.
- [ ] `teststream.sh start` runs mediamtx in a throwaway container (`docker run --rm
      -d --name vigil-mediamtx -p 8554:8554 bluenviron/mediamtx:<pinned>`) and two ffmpeg
      publishers: `testsrc2` 1920x1080 H.264 → `rtsp://127.0.0.1:8554/main`,
      640x360 H.265 → `/sub`. `stop` removes both. `status` prints the URLs.
- [ ] Verify `ffprobe rtsp://127.0.0.1:8554/main` shows h264 1920x1080, and `/sub`
      shows hevc 640x360. Document it in CONTRIBUTING.md.
- [ ] Commit `test: local RTSP test source`.

---

## Phase 1 — Device brain + CLI basics

### Task 1.1: Config and layout model
**Files:** create `Sources/VigilCore/Config.swift`, `Sources/VigilCore/Layout.swift`;
tests `Tests/VigilCoreTests/ConfigTests.swift`, `LayoutTests.swift`.
**Produces:**
- `public struct VigilConfig: Codable, Sendable { var devices: [DeviceConfig] }` with
  `static func load(from: URL) throws -> VigilConfig`, `func save(to: URL) throws`,
  `static var defaultURL: URL`.
- `public struct DeviceConfig: Codable, Sendable { id: String; vendor: Vendor; host: String; httpPort: Int?; rtspPort: Int; tls: Bool; username: String; tlsPin: String?; name: String?; maxChannels: Int }`
  (TOML keys snake_case; `http_port = 0` or absent means no HTTP API; `rtsp_port` defaults to 554;
  `max_channels` defaults to 16),
  `public enum Vendor: String, Codable, Sendable { case hikvision, axis }`.
- `public struct Layout: Codable, Sendable { name: String; preset: String?; grid: [Int]?; cells: [Cell] }`,
  `public struct Cell: Codable, Sendable { camera: String; row: Int; col: Int; rowspan: Int; colspan: Int; profile: String? }`,
  `static func preset(_ name: String, cameras: [String]) throws -> Layout`,
  `func validate() throws` (`LayoutError.overlap(cellA:cellB:)`, `.outOfBounds`, `.unknownPreset`).
- [ ] Tests: `testRoundTripDevices` (save → load equal); `testRejectsBadDeviceId`
      (`Lobby Cam` → `ConfigError.invalidDeviceId`); `testPreset2x2Has4Cells`;
      `testPreset1Plus5` (cell 0 spans 2x2 in a 3x3 grid, then 5 single cells);
      `testOverlapRejected`; `testAllPresetsValidate` over
      `1, 2, 2x2, 3x3, 4x4, 5x5, 1+5, 1+7, 1+12, 2+8`.
- [ ] Implement; commit `feat(core): config and layout model`.

### Task 1.2: Secret store
**Files:** create `Sources/VigilCore/SecretStore.swift`; test `SecretStoreTests.swift`.
**Produces:** `public protocol SecretStore: Sendable { func password(for deviceId: String) throws -> String?; func setPassword(_: String, for: String) throws; func deletePassword(for: String) throws }`;
`KeychainSecretStore` (service `io.github.pom11.vigil`, account = device id,
`kSecAttrSynchronizable = false`); `EnvSecretStore(wrapping:)` that reads
`VIGIL_PASSWORD_<ID>` (id upper-cased, `-` → `_`) first; `MemorySecretStore` for tests.
- [ ] Tests: `testEnvOverridesWrapped`; `testEnvKeyMapping` (`nvr-1` → `VIGIL_PASSWORD_NVR_1`);
      `testKeychainRoundTrip` runs only when `VIGIL_KEYCHAIN_TESTS=1` and cleans up.
- [ ] Commit `feat(core): keychain secret store`.

### Task 1.3: Digest authentication
**Files:** create `Sources/VigilCore/Digest.swift`; test `DigestTests.swift`.
**Produces:** `public enum DigestAlgorithm: String, Sendable { case md5 = "MD5", sha256 = "SHA-256", md5Sess = "MD5-sess", sha256Sess = "SHA-256-sess" }`;
`public struct DigestChallenge: Sendable { init(header: String) throws; realm, nonce, opaque: String?; qop: [String]; algorithm: DigestAlgorithm; stale: Bool }`;
`public struct DigestAuthorizer: Sendable { mutating func header(method: String, uri: String, username: String, password: String, cnonce: String? = nil) -> String }`
(it tracks `nc`).
- [ ] Tests with the RFC 7616 §3.9.1 vector (user `Mufasa`, password
      `Circle of Life`, realm `http-auth@example.org`, uri `/dir/index.html`, nonce
      `7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v`, cnonce
      `f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ`, nc `00000001`, qop `auth`):
      `testRFC7616MD5` expects `response="8ca523f5e9506fed4657c9700eebdbec"`;
      `testRFC7616SHA256` expects
      `response="753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1"`.
      `testParsesQuotedCommaInRealm`; `testNcIncrements`;
      `testSpecialCharPasswords` (round-trip against FakeCam for `a"b`, `x:y`, `p\q`,
      `ö ü`).
- [ ] Commit `feat(core): HTTP Digest (MD5/SHA-256/-sess)`.

### Task 1.4: Device HTTP client, lockout guard, TLS TOFU
**Files:** create `Sources/VigilCore/DeviceHTTPClient.swift`,
`Sources/VigilCore/LockoutGuard.swift`, `Sources/VigilCore/TLSPin.swift`; test
`DeviceHTTPClientTests.swift`.
**Produces:** `public actor LockoutGuard { static let shared; func isRejected(_ deviceId: String) -> Bool; func markRejected(_:); func clear(_:) }`;
`public final class DeviceHTTPClient: Sendable { init(device: DeviceConfig, secrets: SecretStore, guard: LockoutGuard = .shared); func get(_ path: String) async throws -> (Data, HTTPURLResponse) }`;
`public enum DeviceError: Error, Equatable { case credentialRejected(deviceId: String), basicOverPlainHTTP, tlsPinMismatch(expected: String, got: String), tlsUnpinned(fingerprint: String), timeout, http(Int), unreachable }`.
Flow: request → 401 → one Digest answer → 401 again ⇒ `markRejected` +
`credentialRejected`. Any later call for that device throws before touching the
network. `stale=true` allows exactly one re-answer.
- [ ] Tests (FakeCam): `testWrongPasswordHitsDeviceOnce` (`failedAuthCount == 1` after
      **two** `get` calls); `testStaleNonceRetriesOnce`; `testBasicRefusedOverHTTP`;
      `testUnreachableTimesOutUnder6s` (192.0.2.1:9, measured);
      `testPinMismatchIsHardError` and `testUnpinnedReturnsFingerprint` (TLS FakeCam
      with a self-signed identity generated in the test).
- [ ] Commit `feat(core): device HTTP client with lockout guard and TLS pinning`.

### Task 1.5: ISAPI models (parse only)
**Files:** create `Sources/VigilHikvision/ISAPIModels.swift`,
`Sources/VigilHikvision/ISAPIXML.swift`; fixtures `Tests/Fixtures/hikvision/`
(`deviceInfo.xml`, `deviceInfo_noxmlns.xml`, `streamingChannels_camera.xml`,
`streamingChannels_nvr.xml`, `inputProxyChannels.xml`, `inputProxyChannelsStatus.xml`;
synthetic, TEST-NET only); test `Tests/VigilHikvisionTests/ISAPIModelTests.swift`.
**Produces:** `struct HikDeviceInfo { deviceName, model, serialNumber, firmwareVersion, deviceType: String }`,
`struct HikStreamingChannel { id: Int; channelName: String; enabled: Bool; codec: String; width: Int; height: Int; maxFrameRate: Int }`,
`struct HikInputChannel { id: Int; name: String; online: Bool }`,
`enum ISAPIParse { static func deviceInfo(_: Data) throws -> HikDeviceInfo; static func streamingChannels(_: Data) throws -> [HikStreamingChannel]; static func inputChannels(_: Data, status: Data?) throws -> [HikInputChannel] }`.
`maxFrameRate` is in hundredths in ISAPI (`2500` → 25).
- [ ] Tests: each fixture parses; `testNamespaceVariantsEqual` (review focus 4);
      `testFrameRateHundredths`; `testOfflineChannelFlagged`.
- [ ] Commit `feat(hikvision): ISAPI model parsing`.

### Task 1.6: Hikvision driver
**Files:** create `Sources/VigilCore/DeviceDriver.swift` (protocol + shared types),
`Sources/VigilHikvision/HikvisionDriver.swift`; test `HikvisionDriverTests.swift`.
**Produces (VigilCore):** `public protocol DeviceDriver: Sendable { func probe() async throws -> DeviceInfo; func channels() async throws -> [Channel]; func streams(for channel: Channel) async throws -> [StreamProfile]; func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data; func rtspURL(for profile: StreamProfile) -> URL }`;
`DeviceInfo { vendor, model, serial, firmware, name }`,
`Channel { number: Int; name: String; online: Bool }`,
`StreamProfile { id: String; role: StreamRole (.main/.sub/.third); codec: String; width: Int; height: Int; fps: Int }`;
`func makeDriver(_ device: DeviceConfig, client: DeviceHTTPClient) -> DeviceDriver`.
**Hikvision mapping:** camera → channel 1 with streams 101/102/103. NVR (deviceType
contains `NVR` or InputProxy answers 200) → channels from InputProxy, streams from
`/ISAPI/Streaming/channels` filtered by `id / 100 == channel`. The RTSP URL is
`rtsp(s)://host:554/Streaming/Channels/<id>`, without credentials in the URL.
- [ ] Tests (FakeCam with the fixtures): `testCameraProbe`; `testNVRChannelsIncludeOffline`
      (review focus 2); `testRTSPURLHasNoCredentials`; `testSnapshotHitsPictureEndpoint`.
- [ ] Commit `feat(hikvision): ISAPI driver`.

### Task 1.6b: RTSP-only channel discovery (devices without an HTTP API)
**Files:** create `Sources/VigilStream/RTSPProbe.swift`; test `Tests/VigilStreamTests/RTSPProbeTests.swift`.
Links IPCamKit (first use; start + stop only, no frames).
**Produces:** `public struct RTSPProbe: Sendable { func probeChannels(device: DeviceConfig, secrets: SecretStore, guard: LockoutGuard) async throws -> [ProbedChannel] }`,
`ProbedChannel { number: Int; main: StreamProfile?; sub: StreamProfile?; empty: Bool }`.
Rules: probe `<n>01` and `<n>02` for `n = 1...maxChannels`, at most 4 in flight. A 404
means an empty slot and probing continues (gaps are normal). The **first** auth
rejection calls `markRejected` and stops all probing at once (lockout guard). Codec
and resolution come from IPCamKit's description. The Hikvision driver uses this when
`httpPort` is nil/0; `probe` then reports `api = "rtsp-only"`.
- [ ] Tests against the local RTSP test source (`scripts/teststream.sh`, paths
      aliased to `/Streaming/Channels/101`, `/102`, `/301`, `/302`; `201` absent):
      `testGapsAreEmptyNotErrors` (channels 1 and 3 found, 2 empty);
      `testAuthRejectStopsProbe` (wrong password → exactly one failed DESCRIBE across the
      whole probe, measured on the test server's auth log); `testCodecAndResolution`.
- [ ] Commit `feat(stream): RTSP-only channel discovery`.

### Task 1.7: VAPIX models (parse only)
**Files:** create `Sources/VigilAxis/VAPIXModels.swift`; fixtures `Tests/Fixtures/axis/`
(`basicdeviceinfo.json`, `apidiscovery.json`, `streamprofile_list.json`,
`param_imagesource.txt`); test `VAPIXModelTests.swift`.
**Produces:** `AxisDeviceInfo { prodShortName, prodNbr, serialNumber, version }`,
`AxisStreamProfile { name: String; parameters: String }` (the parameters are parsed
into `[String: String]`), `enum VAPIXParse { basicDeviceInfo, apiDiscovery, streamProfiles, imageSources(param text) -> Int }`.
- [ ] Tests per fixture; `testStreamProfileParamsParsed`
      (`videocodec=h265&resolution=640x360&fps=10`).
- [ ] Commit `feat(axis): VAPIX model parsing`.

### Task 1.8: Axis driver
**Files:** create `Sources/VigilAxis/AxisDriver.swift`; test `AxisDriverTests.swift`.
Channels = image sources (`camera=N`, 1-based). Streams = device stream profiles,
plus synthesized `main` (native resolution, h264) and `sub` (640x360, h264, 10 fps)
when the device has none. RTSP:
`rtsp(s)://host:554/axis-media/media.amp?camera=N&<profile params>`. Snapshot:
`/axis-cgi/jpg/image.cgi?camera=N`.
- [ ] Tests: `testProbe`; `testMultiSensorChannels` (`imageSources = 4` → 4 channels);
      `testSynthesizedSubWhenNoProfiles`; `testRTSPURLHasNoCredentials`.
- [ ] Commit `feat(axis): VAPIX driver`.

### Task 1.9: `vigil device` commands
**Files:** create `Sources/vigil/DeviceCommand.swift`, `Sources/vigil/Output.swift`;
test `Tests/vigilTests/DeviceCommandTests.swift` (run the command structs
in-process with a temp `VIGIL_CONFIG` and `MemorySecretStore`).
Commands: `device add <id> --vendor hikvision|axis --host H [--http-port P|--no-http] [--rtsp-port P] [--tls] --user U [--password-stdin]`
(prompts with echo off otherwise; on TLS, shows the fingerprint and asks to pin, or
uses `--pin <hex>`); `device ls`; `device rm <id>` (also deletes the Keychain item);
`device probe <id>`. Exit codes: 0 ok, 2 usage, 3 network/timeout, 4 auth rejected,
5 TLS pin.
- [ ] Tests: `testAddWritesConfigNotPassword` (the config file contains no password
      bytes); `testProbeJSONShape` (keys `device`, `info`, `channels[].streams[]`);
      `testAuthRejectedExit4`; `testUnreachableExit3`.
- [ ] Commit `feat(cli): device add/ls/rm/probe`.

### Task 1.10: `vigil snap`
**Files:** create `Sources/vigil/SnapCommand.swift`; test `SnapCommandTests.swift`.
`vigil snap <camera> [-o path] [--profile main|sub]`. With no `-o`, it writes
`./<device>-<channel>-<yyyyMMdd-HHmmss>.jpg`. It prints the path, or `{path, bytes}`
with `--json`. Inline display arrives with VigilTerm in Phase 2.
- [ ] Tests: `testWritesJPEGMagic` (file starts with `FF D8`); `testCameraRefParsing`
      (`nvr-1/3` → device `nvr-1`, channel 3; `cam` → channel 1; `a/0` → usage error).
- [ ] Commit `feat(cli): snap`.

### Task 1.11: `vigil doctor`
**Files:** create `Sources/vigil/DoctorCommand.swift`, `Sources/VigilCore/Doctor.swift`;
test `DoctorTests.swift`.
Per device, a row with status ok/warn/fail: reachable, auth ok, admin-class user
(Hikvision `/ISAPI/Security/users` userLevel `Administrator`; Axis `pwdgrp` admin
group, read only when the user may read it, otherwise `unknown`), TLS pinned vs
plain HTTP, substream present, clock skew > 60 s (device time vs local). Exit 1 if
any row is `fail`.
- [ ] Tests: `testAdminUserWarns`; `testPlainHTTPWarns`; `testMissingSubstreamWarns`;
      `testRejectedCredentialFails`.
- [ ] Commit `feat(cli): doctor`.

### Task 1.12: `vigil discover`
**Files:** create `Sources/VigilCore/Discovery/SADP.swift`,
`Sources/VigilCore/Discovery/WSDiscovery.swift`,
`Sources/VigilCore/Discovery/Bonjour.swift`, `Sources/vigil/DiscoverCommand.swift`;
fixtures `Tests/Fixtures/discovery/` (`sadp_reply.xml`, `ws_probematch.xml`); test
`DiscoveryParseTests.swift`.
**Produces:** `struct DiscoveredDevice { vendor: Vendor?; host: String; model: String?; serial: String?; source: String }`,
`func discover(timeout: Duration) async -> [DiscoveredDevice]`, deduplicated by host.
The command prints a table and hints `vigil device add …` for each device. It never
adds devices.
- [ ] Tests: parse fixtures; `testDedupByHostPrefersVendorSource`.
- [ ] Commit `feat(cli): discover`.

### Task 1.13: Phase 1 acceptance (operator devices)
**Files:** create `scripts/acceptance.sh` (phase 1 section), `docs/acceptance.md`.
With the operator's devices in the local config (first one: a Hikvision NVR reachable
over RTSP only, 6 live channels with gaps), it runs `device probe`, `snap`
(main + sub) and `doctor` on each device, plus the lockout check (add a throwaway
device entry with a wrong password, run `probe` twice, then read the device log via
the operator: exactly one failed login).
- [ ] Results go in `docs/acceptance.md` with masked hosts. The gate in the
      superplan is met when every row passes.
