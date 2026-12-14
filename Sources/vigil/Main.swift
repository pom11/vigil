import ArgumentParser
import VigilCore

// The root command, plus the ONE line that makes the `device` family reachable.
//
// Two deviations from this card's file list, both here, both disclosed in the
// PR body:
//
//   1. `subcommands:` — the card lists only DeviceCommand.swift, Output.swift
//      and the test file, but a `vigil device ...` that no binary can reach is
//      not a CLI, and the card's own definition of done demands five exit codes
//      produced by real command lines.
//   2. `ParsableCommand` → `AsyncParsableCommand` — `device probe` awaits a
//      device, and ArgumentParser refuses an async subcommand under a
//      synchronous root. Taken at the root, that costs one word; left to each
//      command, it would cost a blocking shim per command.
//
// Everything else about this file stays as Task 0.1 wrote it.
@main
struct VigilCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vigil",
        abstract: "Local-first viewer for Hikvision and Axis cameras and recorders.",
        version: "vigil \(Vigil.version)",
        subcommands: [Device.self, Snap.self, Doctor.self, Discover.self]
    )
}
