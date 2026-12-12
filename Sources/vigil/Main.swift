import ArgumentParser
import VigilCore

@main
struct VigilCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vigil",
        abstract: "Local-first viewer for Hikvision and Axis cameras and recorders.",
        version: "vigil \(Vigil.version)"
    )
}
