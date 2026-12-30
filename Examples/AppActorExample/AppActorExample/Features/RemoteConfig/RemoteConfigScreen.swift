import SwiftUI
import AppActor

struct RemoteConfigScreen: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = RemoteConfigViewModel()

    var body: some View {
        ExampleScreen(
            title: "Remote Config",
            subtitle: "Fetch server config values, check the last load time, and inspect entries.",
            icon: "slider.horizontal.3",
            tint: PRTheme.accent,
            badgeText: vm.configs == nil ? "Configs not loaded" : "Configs loaded",
            badgeColor: vm.configs == nil ? PRTheme.warning : PRTheme.success
        ) {
            PRCard {
                VStack(alignment: .leading, spacing: PRTheme.spacing) {
                    SectionHeader(
                        "Actions",
                        icon: "square.grid.2x2.fill",
                        color: PRTheme.success,
                        subtitle: "Trigger the remote config endpoint manually"
                    )

                    ActionTile(
                        title: "Load Configs",
                        icon: "arrow.down.circle.fill",
                        color: PRTheme.accent,
                        subtitle: "Fetched and cached config items",
                        action: vm.loadConfigs
                    )
                }
            }

            if let date = vm.lastLoadDate {
                PRCard {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader("Status", icon: "info.circle.fill", color: PRTheme.info)
                        InfoRow(
                            label: "Items",
                            value: "\(vm.configs?.items.count ?? 0)"
                        )
                        InfoRow(
                            label: "Last Load",
                            value: date.formatted(date: .omitted, time: .standard)
                        )
                    }
                }
            }

            if let configs = vm.configs {
                PRCard {
                    VStack(alignment: .leading, spacing: PRTheme.spacing) {
                        SectionHeader(
                            "Remote Configs (\(configs.items.count))",
                            icon: "slider.horizontal.3",
                            color: PRTheme.accent,
                            subtitle: "Keys, values, and rule outputs"
                        )

                        if configs.items.isEmpty {
                            EmptyStateView("No remote configs available")
                        } else {
                            ForEach(configs.items, id: \.key) { item in
                                ConfigItemRow(item: item)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { vm.appState = appState }
    }
}
