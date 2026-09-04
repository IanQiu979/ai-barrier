import AppKit
import SwiftUI
import AIBarrierKit

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var mode: FolderMode = .closedUntilHuman

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                step("1", "Folder", active: model.onboarding.step == .folder)
                Rectangle().fill(VaultTheme.border).frame(width: 52, height: 1)
                step("2", "Tools", active: model.onboarding.step == .tools)
            }
            .padding(.top, 26)
            Spacer(minLength: 24)
            if model.onboarding.step == .folder { folderStep } else { toolsStep }
            Spacer(minLength: 24)
        }
        .padding(.horizontal, 54)
        .background(VaultTheme.background)
        .foregroundStyle(VaultTheme.primary)
    }

    private func step(_ number: String, _ label: String, active: Bool) -> some View {
        HStack(spacing: 7) {
            Text(number).font(.caption.weight(.bold)).frame(width: 22, height: 22)
                .background(active ? VaultTheme.teal : VaultTheme.panel, in: Circle())
                .foregroundStyle(active ? VaultTheme.background : VaultTheme.secondary)
            Text(label).font(.subheadline.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? VaultTheme.primary : VaultTheme.secondary)
        }
    }

    private var folderStep: some View {
        VStack(spacing: 22) {
            Image(systemName: "lock.square.stack.fill").font(.system(size: 52)).foregroundStyle(VaultTheme.teal)
            VStack(spacing: 8) {
                Text("Choose what to protect").font(.system(size: 28, weight: .bold))
                Text("Start with the folder that matters. Tool rules come next.")
                    .foregroundStyle(VaultTheme.secondary)
            }
            Picker("Protection mode", selection: $mode) {
                Text("Vault — closed until Touch ID").tag(FolderMode.closedUntilHuman)
                Text("Watch — lock when AI appears").tag(FolderMode.openUntilAI)
            }
            .pickerStyle(.radioGroup).frame(width: 300, alignment: .leading)
            Button { chooseFolder() } label: { Label("Choose a folder", systemImage: "folder.badge.plus") }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(VaultTheme.teal)
        }
        .frame(maxWidth: 520)
    }

    private var toolsStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set tool rules").font(.system(size: 26, weight: .bold))
                Text("Every catalogued tool starts on Block. Change only what needs a different rule.")
                    .foregroundStyle(VaultTheme.secondary)
            }
            VaultCard(title: "Global tool policy") {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.onboarding.config?.tools ?? [], id: \.id) { tool in
                            HStack {
                                Image(systemName: tool.mode == .block ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(VaultTheme.color(for: tool.mode))
                                Text(tool.name)
                                Spacer()
                                Picker("Mode for \(tool.name)", selection: Binding(get: { tool.mode }, set: { model.setOnboardingToolMode(id: tool.id, mode: $0) })) {
                                    ForEach(ToolMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                                }
                                .labelsHidden().pickerStyle(.segmented).frame(width: 220)
                            }
                            .padding(.vertical, 8)
                            if tool.id != model.onboarding.config?.tools.last?.id { Divider().overlay(VaultTheme.border) }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            HStack {
                Spacer()
                Button("Start protecting") { model.finishOnboarding() }
                    .disabled(model.busy)
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(VaultTheme.teal)
            }
        }
        .frame(maxWidth: 650)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = mode == .closedUntilHuman ? "Choose an empty folder for your vault" : "Choose a folder to watch"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path { model.chooseOnboardingFolder(path, mode: mode) }
    }
}
