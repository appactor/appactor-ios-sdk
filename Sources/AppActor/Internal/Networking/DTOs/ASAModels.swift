import Foundation

// MARK: - ASA Attribution

/// POST /v1/asa/attribution — request body
struct AppActorASAAttributionRequest: Encodable, Sendable {
    let userId: String
    let attributionToken: String
    let osVersion: String?
    let appVersion: String?
    let libVersion: String?
    let firstInstallOnDevice: Bool?
    let firstInstallOnAccount: Bool?
    let installDate: String?
}

/// POST /v1/asa/attribution — response body `{ status, attribution }`
struct AppActorASAAttributionResponseDTO: Decodable, Sendable {
    let status: String
    let attribution: AppActorASAAttributionResultDTO
}

/// Attribution result within the response.
struct AppActorASAAttributionResultDTO: Decodable, Sendable {
    let attributionStatus: String
    let resolutionSource: String?
    let appleOrgId: Int?
    let campaignId: Int?
    let campaignName: String?
    let adGroupId: Int?
    let adGroupName: String?
    let keywordId: Int?
    let keywordName: String?
    let creativeSetId: Int?
    let adId: Int?
    let conversionType: String?
    let claimType: String?
    let region: String?
    let supplyPlacement: String?
    let clickDate: String?
    let impressionDate: String?

    init(
        attributionStatus: String,
        resolutionSource: String? = nil,
        appleOrgId: Int? = nil,
        campaignId: Int? = nil,
        campaignName: String? = nil,
        adGroupId: Int? = nil,
        adGroupName: String? = nil,
        keywordId: Int? = nil,
        keywordName: String? = nil,
        creativeSetId: Int? = nil,
        adId: Int? = nil,
        conversionType: String? = nil,
        claimType: String? = nil,
        region: String? = nil,
        supplyPlacement: String? = nil,
        clickDate: String? = nil,
        impressionDate: String? = nil
    ) {
        self.attributionStatus = attributionStatus
        self.resolutionSource = resolutionSource
        self.appleOrgId = appleOrgId
        self.campaignId = campaignId
        self.campaignName = campaignName
        self.adGroupId = adGroupId
        self.adGroupName = adGroupName
        self.keywordId = keywordId
        self.keywordName = keywordName
        self.creativeSetId = creativeSetId
        self.adId = adId
        self.conversionType = conversionType
        self.claimType = claimType
        self.region = region
        self.supplyPlacement = supplyPlacement
        self.clickDate = clickDate
        self.impressionDate = impressionDate
    }
}

/// Internal attribution result.
struct AppActorASAAttributionResult: Sendable {
    let attributionStatus: AppActorASAAttributionStatus
    let resolutionSource: String?
    let appleOrgId: Int?
    let campaignId: Int?
    let campaignName: String?
    let adGroupId: Int?
    let adGroupName: String?
    let keywordId: Int?
    let keywordName: String?
    let creativeSetId: Int?
    let adId: Int?
    let conversionType: String?
    let claimType: String?
    let region: String?
    let supplyPlacement: String?
    let clickDate: String?
    let impressionDate: String?

    init(dto: AppActorASAAttributionResultDTO) {
        self.attributionStatus = AppActorASAAttributionStatus(rawValue: dto.attributionStatus) ?? .error
        self.resolutionSource = dto.resolutionSource
        self.appleOrgId = dto.appleOrgId
        self.campaignId = dto.campaignId
        self.campaignName = dto.campaignName
        self.adGroupId = dto.adGroupId
        self.adGroupName = dto.adGroupName
        self.keywordId = dto.keywordId
        self.keywordName = dto.keywordName
        self.creativeSetId = dto.creativeSetId
        self.adId = dto.adId
        self.conversionType = dto.conversionType
        self.claimType = dto.claimType
        self.region = dto.region
        self.supplyPlacement = dto.supplyPlacement
        self.clickDate = dto.clickDate
        self.impressionDate = dto.impressionDate
    }
}

/// Attribution status enum matching backend's `"attributed" | "organic" | "error" | "unresolved"`.
enum AppActorASAAttributionStatus: String, Sendable {
    case attributed
    case organic
    case unresolved
    case error
}
