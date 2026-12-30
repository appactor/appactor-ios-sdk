import SwiftUI
import UIKit
import AppActorUI

struct ScreensTab: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case preview = "Preview"
        case placement = "Placement"
        var id: String { rawValue }
    }

    private enum PlacementEnvironment: String, CaseIterable, Identifiable {
        case sandbox = "Sandbox"
        case production = "Production"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .preview
    @State private var selectedEnv: PlacementEnvironment = .sandbox
    @State private var input: String = ""
    @State private var isBusy: Bool = false
    @State private var statusMessage: String?
    @State private var statusIsError: Bool = false

    var body: some View {
        ExampleScreen(
            title: "Screens",
            subtitle: "Test isolated preview links or live placements.",
            icon: "rectangle.stack.fill",
            badgeText: mode == .preview ? "Preview (isolated)" : selectedEnv.rawValue,
            badgeColor: mode == .preview ? PRTheme.info : (selectedEnv == .sandbox ? PRTheme.warning : PRTheme.success)
        ) {
            PRCard {
                VStack(alignment: .leading, spacing: PRTheme.spacing) {
                    Picker("Mode", selection: $mode) {
                        ForEach(Mode.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .placement {
                        Picker("Environment", selection: $selectedEnv) {
                            ForEach(PlacementEnvironment.allCases) { env in
                                Text(env.rawValue).tag(env)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    HStack(spacing: 8) {
                        PRTextField(
                            placeholder: mode == .preview ? "Preview token or appactor:// link" : "Placement key",
                            text: $input,
                            keyboardType: mode == .preview ? .URL : .default
                        )
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                input = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(PRTheme.accent)
                                .frame(width: 42, height: 42)
                                .background(PRTheme.accent.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Paste")
                    }

                    PRActionButton("Open Screen", icon: "play.fill", color: PRTheme.accent) {
                        Task { await openScreen() }
                    }
                    .disabled(isBusy)
                    .opacity(isBusy ? 0.6 : 1)

                    if mode == .placement {
                        PRActionButton("Preload", icon: "arrow.down.circle.fill", color: PRTheme.info) {
                            Task { await preload() }
                        }
                        .disabled(isBusy)
                        .opacity(isBusy ? 0.6 : 1)
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(statusIsError ? PRTheme.error : PRTheme.success)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onChange(of: mode) { _ in
            statusMessage = nil
        }
    }

    @MainActor
    private func openScreen() async {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setStatus(mode == .preview ? "Enter a preview token or URL." : "Enter a placement key.", isError: true)
            return
        }
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        if mode == .preview {
            AppActorUI.shared.configure(environment: .sandbox)
            let result = await AppActorUI.shared.presentPreview(tokenOrURL: trimmed)
            switch result {
            case .success:
                setStatus("Preview opened.", isError: false)
            case .failure(let error):
                setStatus(describe(error), isError: true)
            }
        } else {
            AppActorUI.shared.configure(environment: selectedEnv == .sandbox ? .sandbox : .production)
            let result = await AppActorUI.shared.present(placementKey: trimmed)
            switch result {
            case .success:
                setStatus("Placement opened.", isError: false)
            case .failure(let error):
                setStatus(describe(error), isError: true)
            }
        }
    }

    @MainActor
    private func preload() async {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setStatus("Enter a placement key.", isError: true)
            return
        }
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        AppActorUI.shared.configure(environment: selectedEnv == .sandbox ? .sandbox : .production)
        let result = await AppActorUI.shared.preloadPlacement(trimmed)
        switch result {
        case .success:
            setStatus("Preloaded \(trimmed).", isError: false)
        case .failure(let error):
            setStatus(describe(error), isError: true)
        }
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusMessage = message
        statusIsError = isError
    }

    private func describe(_ error: Error) -> String {
        "\(error)"
    }
}
