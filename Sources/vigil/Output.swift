import Foundation

// One door for every byte this CLI prints.
//
// Task 1.9 (`device`) is the first card to render anything. Tasks 1.10 (`snap`),
// 1.11 (`doctor`) and 1.12 (`discover`) are the next three, and each of them was
// going to need the same two things: a human line for a terminal, and a stable
// machine-readable document for `--json`. The failure mode of three cards
// discovering that need independently is three formatters, which means three
// JSON key casings, three escaping behaviours, and — the one that actually
// matters here — three places a secret could be printed by accident.
//
// So: `Output.emit(text:json:)` is the ONLY success rendering path in this CLI,
// and the JSON encoder below is the only encoder. A later command that finds
// itself calling `print` directly, or building a `JSONEncoder`, is a bug to fix
// in this file — not a reason to add a second renderer.
//
// The error half is deliberately NOT the same door: a failure line belongs on
// stderr whether or not `--json` was asked for, because it is the one thing an
// operator reads while the machine is misbehaving, and a shell script that
// redirects stdout to a file still needs to see it. `Output.error(_:)` is that
// one door for stderr, and it never carries a credential value — see the rule
// on `emit` below, which applies to it just as hard.

/// One line of the CLI's output, and the only thing a command sends to a stream.
///
/// A `Sink` is a function rather than `FileHandle.standardOutput` on purpose:
/// Task 1.9's tests run the commands in-process (a temp `VIGIL_CONFIG`, a
/// `MemorySecretStore`, no device), and a test that wants to read what the
/// operator would have to read has to be able to catch it.
typealias Sink = @Sendable (String) -> Void

/// The CLI's rendering surface: one entry point per stream, both injectable.
struct Output: Sendable {
    /// Whether `--json` was given. Decided once, by the flag, at the command.
    let json: Bool
    /// Where success output goes. Production: stdout. Tests: a buffer.
    let sink: Sink
    /// Where failure output goes. Production: stderr. Tests: a buffer.
    let errorSink: Sink

    init(json: Bool = false, sink: @escaping Sink = { print($0) },
         errorSink: @escaping Sink = { FileHandle.standardError.write(Data("\($0)\n".utf8)) }) {
        self.json = json
        self.sink = sink
        self.errorSink = errorSink
    }

    /// THE success rendering entry point for this CLI.
    ///
    /// `text` is what a human at a terminal sees. `payload` is what `--json`
    /// emits, and — because a command is not allowed to hold two answers to the
    /// same question — it must be the SAME facts as `text`, shaped as a type.
    /// If the two disagree, the payload is right and the text line is the bug.
    ///
    /// ### The credential rule, which is why this is one function and not two
    ///
    /// A command passes its facts to this function and to no other printer. That
    /// is what makes "no secret is ever printed" a claim with one place to check
    /// instead of a review habit: the payload types in this target carry config
    /// facts and device facts, never a password, a Keychain value, an
    /// Authorization header or a digest — and because there is exactly one
    /// rendering path, an accidental leak has a single, greppable home. The
    /// payload is `Encodable`, so a field added to a payload type is a field
    /// that ships in `--json`: add a secret-bearing field to a payload and the
    /// leak is one `grep` away, which is the point.
    ///
    /// JSON is pretty-printed, keys sorted by `JSONEncoder`'s `.sortedKeys` — so
    /// the document is byte-stable across runs and diffable in a shell test.
    /// Key spelling is whatever the payload's `CodingKeys` say; each payload
    /// spells its own snake_case, explicitly, rather than inheriting a
    /// strategy that would silently rename a future camelCase field.
    func emit<Payload: Encodable & Sendable>(text: String, json payload: Payload) {
        if json {
            sink(Output.encodeJSON(payload))
        } else if !text.isEmpty {
            sink(text)
        }
    }

    /// THE failure rendering entry point. One line, to stderr, in both modes.
    ///
    /// Callers pass a message assembled from identifiers — a device id, a
    /// channel number, a fingerprint — never a credential value. The exit code
    /// is the caller's business (`VigilExit`, in `DeviceCommand.swift`); this
    /// function only prints, because a script reads the code and a human reads
    /// this line, and both must be right.
    func error(_ message: String) {
        errorSink(message)
    }

    /// The one JSON encoder in this target.
    ///
    /// Internal, not private: a test asserts the exact document a command
    /// produces, and must be able to encode the same payload the same way to
    /// compare against the captured sink.
    static func encodeJSON<Payload: Encodable>(_ payload: Payload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(payload)
            return String(decoding: data, as: UTF8.self)
        } catch {
            // An Encodable conformance that fails to encode is a programming
            // error in this target, not a runtime condition an operator can act
            // on. It must still not crash the CLI: a wall-grid script asking for
            // JSON gets a named failure on stderr and a non-zero exit, rather
            // than a traceback and a half-written stdout document.
            return "{\"error\":\"vigil could not encode its own output: \(sanitised(error))\"}"
        }
    }

    /// An error's description, flattened to one line and stripped of control
    /// characters, so a message can never forge a second JSON field or a
    /// terminal escape sequence. Never a credential value — the errors reaching
    /// here carry identifiers (see `DeviceError`), but a newline in a message is
    /// a formatting hazard regardless of what is on the other side of it.
    static func sanitised(_ error: Error) -> String {
        let described = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return described
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespaces)
    }
}
