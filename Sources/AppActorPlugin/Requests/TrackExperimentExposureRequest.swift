import AppActor

struct TrackExperimentExposureRequest: AppActorPluginRequest {
    static let method = "track_experiment_exposure"

    let experimentKey: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let reported = try await AppActor.shared.trackExposure(experimentKey: experimentKey)
        return .encoding(["reported": reported])
    }
}
