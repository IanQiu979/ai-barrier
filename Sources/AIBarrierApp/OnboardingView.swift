import AppKit
import SwiftUI
import AIBarrierKit

/// First run for the barrier itself: choose the first folder, then the tool rules. Two steps,
/// no biometrics anywhere.
struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var mode: FolderMode = .closedUntilHuman

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.x8) {
                step("1", "Folder", active: model.onboarding.step == .folder)
                Rectangle().fill(Theme.Line.l2).frame(width: 52, height: 1)
                step("2", "Tools", active: model.onboarding.step == .tools)
            }
            .padding(.top, Theme.Space.titleBarInset)
            Spacer(minLength: Theme.Space.x24)
            if model.onboarding.step == .folder { folderStep } else { toolsStep }
            Spacer(minLength: Theme.Space.x24)
        }
        .padding(.horizontal, 54)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Surface.canvas)
        .foregroundStyle(Theme.Ink.ink1)
    }

    private func step(_ number: String, _ label: String, active: Bool) -> some View {
        HStack(spacing: 7) {
            Text(number).font(Theme.Typography.micro).frame(width: 22, height: 22)
                .background(active ? Theme.Light.ice : Theme.Surface.s3, in: Circle())
                .overlay(Circle().stroke(active ? Theme.Surface.clear : Theme.Line.l2))
                .foregroundStyle(active ? Theme.Surface.onIce : Theme.Ink.ink2)
            Text(label).font(active ? Theme.Typography.label : Theme.Typography.labelRegular)
                .foregroundStyle(active ? Theme.Ink.ink1 : Theme.Ink.ink2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var folderStep: some View {
        VStack(spacing: Theme.Space.x24) {
            MarkView(size: 48)
                .shadow(color: Theme.Light.glow(.sealed), radius: 12)
            VStack(spacing: Theme.Space.x8) {
                Text("Choose what to protect").font(Theme.Typography.title).tracking(Theme.Typography.titleTracking)
                Text("Start with the folder that matters. Tool rules come next.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2)
            }
            HStack(alignment: .top, spacing: 10) {
                ChoiceCard(state: .sealed, selected: mode == .closedUntilHuman, title: "Closed until you",
                           text: "Encrypted and unmounted. Only you open it; every AI tool sees ciphertext.") {
                    mode = .closedUntilHuman
                } control: { EmptyView() }
                ChoiceCard(state: .off, selected: mode == .openUntilAI, title: "Watched",
                           text: "Plain files that lock the moment an unsandboxed AI tool appears.") {
                    mode = .openUntilAI
                } control: { EmptyView() }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 520)
            Button { chooseFolder() } label: { Label("Choose a folder", systemImage: "folder.badge.plus") }
                .buttonStyle(.primaryLarge)
        }
        .frame(maxWidth: 520)
    }

    private var toolsStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set tool rules").font(Theme.Typography.title).tracking(Theme.Typography.titleTracking)
                Text("Every catalogued tool starts on Block. Change only what needs a different rule.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2)
            }
            Card {
                ScrollColumn {
                    VStack(spacing: 0) {
                        ForEach(Array((model.onboarding.config?.tools ?? []).enumerated()), id: \.element.id) { index, tool in
                            HStack(spacing: Theme.Space.x16) {
                                StateLabel(state: StateLight(tool.mode), text: tool.name)
                                Spacer(minLength: 0)
                                Segmented(options: ToolMode.allCases.map { ($0, $0.rawValue.capitalized) },
                                          selection: Binding(get: { tool.mode }, set: { model.setOnboardingToolMode(id: tool.id, mode: $0) }), fill: true)
                                    .frame(width: 220)
                            }
                            .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
                            .frame(minHeight: 44)
                            if index < (model.onboarding.config?.tools.count ?? 0) - 1 { Hairline() }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            HStack {
                Spacer()
                Button("Start protecting") { model.finishOnboarding() }
                    .disabled(model.busy)
                    .buttonStyle(.primaryLarge).keyboardShortcut(.defaultAction)
            }
        }
        .frame(maxWidth: 650)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = mode == .closedUntilHuman ? "Choose an empty folder to keep closed" : "Choose a folder to watch"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path { model.chooseOnboardingFolder(path, mode: mode) }
    }
}

#Preview("Onboarding") { PreviewHost.onboarding }
