import SwiftUI
import VigilCore

/// One device's live tile: the surface, the chip word, and the only two
/// gestures a 2.4 tile has — Watch/Stop and the import dialog.
///
/// The view decides nothing. `model.chip` is the whole state machine
/// (`TileViewModel`), `model.credentials` is the whole import flow
/// (`CredentialImportModel`); this file renders them and forwards taps.
/// Two invariants worth naming because the card demands them:
///
///   * The Watch button is `.disabled(!model.credentials.canWatch)` —
///     the write-first law visible on screen, and belt-and-braces:
///     `begin()` refuses the same way with no UI at all.
///   * The dialog's `SecureField` binds to `pendingSecret` and its Save
///     calls `saveFromDialog()` — save-then-close, never close-then-hope:
///     a refused write leaves the dialog open with its sentence visible.
///     Nothing here reads a password back, displays one, or passes one on.
struct LiveTileView: View {
    @Bindable var model: TileViewModel

    var body: some View {
        VStack(spacing: 10) {
            TileSurfaceView(frames: model.frames)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Video surface for \(model.device.id)")

            HStack(spacing: 10) {
                chip
                Spacer()
                if model.isWatching {
                    Button("Stop") { model.end() }
                } else {
                    Button("Watch") { model.begin() }
                        .disabled(!model.credentials.canWatch)
                }
                Button("Import…") {
                    model.credentials.openDialog()   // stale typing never survives
                }
            }
        }
        .frame(minHeight: 260)
        .sheet(isPresented: Binding(
            get: { model.credentials.importDialogShown },
            set: { model.credentials.importDialogShown = $0 }
        )) { importDialog }
    }

    /// The chip word, verbatim from `TileChip.label` — including the
    /// payload states, whose sentences are shown in full because they
    /// name the fix (2.0b: a designed state is displayed, not hidden).
    private var chip: some View {
        let tint: Color = switch model.chip {
        case .live: .green
        case .connecting, .reconnecting, .stale: .orange
        case .locked, .blocked: .red
        case .notImported: .secondary
        }
        return Text(model.chip.label)
            .font(.callout)
            .lineLimit(2)   // a blocked sentence is long; it stays readable
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
            .accessibilityLabel("Tile status: \(model.chip.label)")
    }

    /// The import dialog: type once, Save writes, and only a stored
    /// item enables Watch. The dialog's open/closed state is the model's
    /// (`importDialogShown`) and every button forwards to a model method
    /// — including Save, which closes the dialog only when the write
    /// worked (`saveFromDialog()`). A view that decided this closed the
    /// dialog on failure too, and the 2.4c review named it a defect:
    /// the error sentence existed but nobody could ever see it.
    private var importDialog: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Device password for \(model.device.id)")
                .font(.headline)
            Text("Saved to this app's own Keychain item. vigil never reads the CLI's.")
                .font(.callout)
                .foregroundStyle(.secondary)

            // Explicit binding on purpose: `$model.credentials.pendingSecret`
            // needs a keypath WRITE through `TileViewModel.credentials`,
            // which is a `let` — the compiler is right to refuse, and a
            // hand-made Binding states the truth instead: the reference
            // is read-only, its observable property is written.
            SecureField("password", text: Binding(
                get: { model.credentials.pendingSecret },
                set: { model.credentials.pendingSecret = $0 }
            ))

            // A failed write is its own sentence (`CredentialState`),
            // shown in the dialog where the operator can retry or give up.
            if case .unavailable(let sentence) = model.credentials.state {
                Label {
                    Text(sentence).font(.callout)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    model.credentials.cancelDialog()
                }
                Button("Save") {
                    // No `importDialogShown = false` HERE is the whole fix:
                    // the model closes this only on a write that landed.
                    model.credentials.saveFromDialog()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
