import Foundation
import IPCamKit
import VigilCore

/// The production `StreamSource`: one IPCamKit RTSP session per attempt.
///
/// Deliberately thin — the whole supervisor's contract sits on three
/// methods, and everything project-specific is translation, not logic:
///
///   * the credential arrives as ARGUMENTS to `connect` and goes to
///     `RTSPClientSession`'s `credentials:` parameter, never into a URL
///     (the `IPCamKitSlotProbe` rule, held here too);
///   * `RTSPError.authenticationFailed` becomes `StreamError.authRejected`
///     — the one error the hub's guard gate acts on; everything else
///     travels as itself and buys a backoff, because a reset socket is not
///     evidence against a password;
///   * frames are consumed, so `start()` is not "start + stop only" as in
///     `RTSPProbe` — this is the session that WATCHES, and `stop()` (via
///     `close`) is the TEARDOWN, idempotent by IPCamKit's own shape
///     (calling it twice is safe).
///
/// The video-track rule: a session whose SDP has no video is refused at
/// `connect` (`.unsupported`) — the hub's sample contract is video
/// samples, and an audio-only live session is not something a wall grid
/// can use. `fps`/resolution belong to the probe, not here: this path is
/// samples and nothing else.
public struct IPCamKitStreamSource: StreamSource {
    public init() {}

    public func connect(base: String, streamId: String, username: String,
                        password: String) async throws {
        let session = RTSPClientSession(
            url: "\(base)/Streaming/Channels/\(streamId)",
            credentials: Credentials(username: username, password: password),
            transport: .tcp
        )
        storedSession.value = session
        do {
            let description = try await session.start()
            guard let video = description.video else {
                await session.stop()
                throw RTSPSlotError.unsupported(
                    "live session for \(streamId) carries no video track")
            }
            storedCodec.value = IPCamKitSlotProbe.codecName(video.codec)
        } catch let error as RTSPError {
            await session.stop()
            if case .authenticationFailed = error {
                // The one error the hub's guard gate acts on. The payload
                // is informational — the hub's own StreamKey governs.
                throw StreamError.authRejected(deviceId: streamId)
            }
            throw error   // our incapacity or a dead socket: a backoff, never a guard write
        }
    }

    public func samples() -> ErasedSampleIterator {
        guard let session = storedSession.value else {
            // connect never succeeded for this source (a fresh one is
            // built per attempt, so the hub cannot reach here) — end the
            // iterator rather than crash a session task on a nil unwrap.
            return eraseSamples(EmptyIterator())
        }
        return eraseSamples(VideoFrames(session.frames(),
                                        codec: storedCodec.value ?? ""))
    }

    public func close() async {
        await storedSession.value?.stop()
    }

    // NOTE — the session cannot be a stored property of a struct across
    // connect/samples/close (three calls, one instance, three isolation
    // domains), so it lives in a confined box: ONE source object per
    // attempt, driven by exactly one task, per the StreamSource contract.
    private let storedSession = SessionBox()
    private let storedCodec = CodecBox()
}

private final class CodecBox: @unchecked Sendable {
    private let lock = NSLock()
    private var codec: String?

    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return codec }
        set { lock.lock(); codec = newValue; lock.unlock() }
    }
}

private final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RTSPClientSession?

    var value: RTSPClientSession? {
        get { lock.lock(); defer { lock.unlock() }; return session }
        set { lock.lock(); session = newValue; lock.unlock() }
    }
}

/// Maps IPCamKit's interleaved frame stream to vigil `Sample`s: video
/// frames' NAL units become one buffer each; everything else (audio,
/// metadata, RTCP) is skipped without ending the iteration.
private struct VideoFrames: AsyncIteratorProtocol {
    var base: AsyncThrowingStream<PublicCodecItem, Error>.Iterator
    let codec: String

    init(_ stream: AsyncThrowingStream<PublicCodecItem, Error>, codec: String) {
        base = stream.makeAsyncIterator()
        self.codec = codec
    }

    mutating func next() async throws -> Sample? {
        while true {
            guard let item = try await base.next() else { return nil }
            if case .video(let frame) = item {
                // IPCamKit hands raw NAL units (no start codes); we DELIMIT
                // them AVCC-style (4-byte big-endian length per NAL) rather
                // than concatenate them — bare concatenation has no
                // recoverable NAL boundary, and 2.2's decoder requires a
                // framing it can split. `Sample.data` documents this shape.
                return Sample(codec: codec, data: avccDelimit(frame.nalus),
                              timestamp: frame.timestamp,
                              isKeyframe: frame.isKeyframe)
            }
            // audio/metadata/rtcp: not our contract, keep reading.
        }
    }
}

private struct EmptyIterator: AsyncIteratorProtocol {
    func next() async throws -> Sample? { nil }
}
