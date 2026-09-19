import AppKit
import SwiftUI

/// Mockup 04: first run. The key is shown once, as an object, on the darker right panel. It
/// does not fade in, type on or shimmer. It is generated only when the human asks for it, and
/// persisted only on Continue, which is gated on two acknowledgements.
struct OwnerKeySetupView<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    /// The key, once generated. Previews pass the sample; the live app asks the store.
    @State var key: String?
    @State private var storedElsewhere = false
    @State private var understoodNoRecovery = false
    @State private var generating = false
    @State private var failure: String?
    var done: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            left
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VerticalHairline()
            right
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Theme.Surface.s1)
        }
        .background(Theme.Surface.canvas)
        .foregroundStyle(Theme.Ink.ink1)
    }

    private func generate() {
        generating = true
        failure = nil
        Task {
            do { key = try await store.generateOwnerKey() } catch { failure = error.localizedDescription }
            generating = false
        }
    }

    private func commit() {
        model.vaultAction("Sealing the owner key…") {
            try await store.commitOwnerKey()
            done()
        }
    }

    private var left: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                MarkView(size: 22)
                Text(Brand.name).font(Theme.Typography.brand).foregroundStyle(Theme.Ink.ink2)
            }
            Text("Your owner key")
                .font(Theme.Typography.display).tracking(Theme.Typography.displayTracking).foregroundStyle(Theme.Ink.ink1)
                .padding(.top, 56)
            Text("Generated once, on this Mac, just now. It opens everything you put in the vault and it is the first thing the barrier seals: no AI tool can read it, and this app cannot show it again without you typing it.")
                .font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2).lineSpacing(4)
                .padding(.top, 16).frame(maxWidth: 44 * 9.5, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            Text("Touch ID is not used. A key is something you hold; a fingerprint is something on this Mac.")
                .font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2).lineSpacing(4)
                .padding(.top, 14).frame(maxWidth: 44 * 9.5, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Space.x24)
            HStack(alignment: .top, spacing: Theme.Space.x16) {
                footnote("Where it lives", "Nowhere on this Mac. Only its public half is kept, in the app's own sealed data folder, so items can be sealed without it. Never sent anywhere.")
                footnote("If you lose it", "Sealed items stay sealed. There is no reset, because a reset is a back door.")
            }
        }
        .padding(.top, 88).padding(.leading, 72).padding(.trailing, 64).padding(.bottom, 48)
    }

    private func footnote(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
            Text(text).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var right: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                StatusLight(state: key == nil ? .off : .sealed)
                Text(key == nil ? "Not generated yet · nothing is stored until you continue" : "Shown once · write it down now")
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
            }
            Spacer(minLength: Theme.Space.x24)
            if let key {
                OwnerKeyDisplay(key: key, large: true)
                HStack(spacing: Theme.Space.x8) {
                    Button("Copy") { copy(key) }.buttonStyle(.secondary)
                    Button("Print") { print(key) }.buttonStyle(.secondary)
                }
                .padding(.top, 20)
            } else if generating {
                HStack(spacing: Theme.Space.x8) {
                    ProgressView().controlSize(.small)
                    Text("Generating the key on this Mac…").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.x12) {
                    if let failure {
                        Statement(state: .alert, text: Text("The key could not be generated."), detail: failure)
                    }
                    Button("Generate my key") { generate() }.buttonStyle(.primaryLarge)
                }
            }
            Spacer(minLength: Theme.Space.x24)
            CheckRow(text: "I have stored the key somewhere that is not this Mac", isOn: $storedElsewhere)
            CheckRow(text: "I understand there is no way to recover it", isOn: $understoodNoRecovery).padding(.top, 12)
            HStack {
                Spacer()
                Button("Continue") { commit() }
                    .buttonStyle(.primaryLarge)
                    .disabled(key == nil || !storedElsewhere || !understoodNoRecovery || model.busy)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 28)
        }
        .padding(.top, 88).padding(.leading, 64).padding(.trailing, 72).padding(.bottom, 48)
    }

    private func copy(_ key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(OwnerKeyFormat.formatted(key), forType: .string)
    }

    private func print(_ key: String) {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        text.string = "\(Brand.name) owner key\n\n\(OwnerKeyFormat.formatted(key))\n\nGenerated \(Formatters.longDate(Date())). Keep this somewhere that is not this Mac."
        text.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .medium)
        let operation = NSPrintOperation(view: text)
        operation.showsPrintPanel = true
        operation.run()
    }
}

/// The sidebar's Owner key section: what the key is, when it was set, and the one way to see it
/// again — by typing it.
struct OwnerKeyScreen<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    @State private var typed = ""
    @State private var revealed: String?
    @State private var failure: String?

    var body: some View {
        ContentColumn(title: "Owner key") {
            Text(store.ownerKey.map { "Set \(Formatters.shortDate($0.setAt)) · sealed by the barrier itself" } ?? "Not set")
        } actions: {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: Theme.Space.x16) {
                HeroLight(state: .sealed, title: "Sealed", subtitle: "Only its public half is on this Mac. No AI tool can read it, and this app cannot show it without you typing it.")
                    .frame(maxWidth: 560)
                Card {
                    VStack(alignment: .leading, spacing: Theme.Space.x12) {
                        Text("Show owner key").font(Theme.Typography.subhead).foregroundStyle(Theme.Ink.ink1)
                        Text("Requires typing it. The typed key is checked against the stored public half and shown once if it matches; three misses pause checking for 30 seconds.")
                            .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                        OwnerKeyEntry(text: $typed, autofocus: false)
                        if let revealed {
                            OwnerKeyDisplay(key: revealed).padding(.top, Theme.Space.x8)
                        }
                        if let failure {
                            Statement(state: .alert, text: Text(failure), font: Theme.Typography.label)
                        }
                        HStack {
                            Spacer()
                            Button("Show") { reveal() }.buttonStyle(.primary)
                                .disabled(!OwnerKeyFormat.isComplete(typed) || model.busy || store.ownerKey == nil)
                        }
                    }
                    .padding(Theme.Space.cardPadding)
                }
                .frame(maxWidth: 560)
                LegacyVaultNotice(model: model).frame(maxWidth: 560)
                Text("Touch ID is not used. A key is something you hold; a fingerprint is something on this Mac.")
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
            }
        }
    }

    private func reveal() {
        let key = OwnerKeyFormat.clean(typed)
        failure = nil
        model.vaultAction("Checking the key…") {
            do { revealed = try await store.revealOwnerKey(key); typed = "" }
            catch { failure = error.localizedDescription }
        }
    }
}

#Preview("04 · Owner key setup") {
    PreviewHost.setup
}
