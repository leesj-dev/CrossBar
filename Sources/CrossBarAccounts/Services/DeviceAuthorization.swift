import Foundation

/// Signs in with a code the user types on the provider's page.
func deviceAuthorization(
    provider: String,
    startURL: URL,
    tokenURL: URL,
    clientID: String?,
    scopes: String?,
    startFields: [String: String] = [:],
    headers: [String: String] = [:],
    deniedMessage: String,
    http: any HTTPClient,
    prompt: @Sendable (LoginPrompt) async -> Void
) async throws -> OAuthTokenResponse {
    var fields = startFields
    fields["client_id"] = clientID
    fields["scope"] = scopes
    let start = try await LoginHTTP.postForm(startURL, fields: fields, using: http, headers: headers)
    let device = try LoginHTTP.decode(DeviceCode.self, from: start)
    let candidates = [device.verificationURIComplete, device.verificationURI].compactMap { $0.flatMap { URL(string: $0, relativeTo: startURL)?.absoluteURL } }
    guard let verificationURL = candidates.first(where: { $0.scheme == "https" && $0.host?.isEmpty == false }) else {
        throw LoginError.invalidResponse
    }
    await prompt(.deviceCode(userCode: device.userCode, verificationURL: verificationURL))
    return try await DeviceCodePoller.poll(interval: device.interval ?? 5, expiresIn: TimeInterval(device.expiresIn)) {
        var fields = ["device_code": device.deviceCode, "grant_type": "urn:ietf:params:oauth:grant-type:device_code"]
        fields["client_id"] = clientID
        let response = try await LoginHTTP.postForm(tokenURL, fields: fields, using: http, headers: headers)
        if let token = try? JSONDecoder().decode(OAuthTokenResponse.self, from: response.body) {
            return .complete(token)
        }
        if response.statusCode == 429, let slower = DeviceCodePollResult<OAuthTokenResponse>.retrying(response) { return slower }
        return switch ProviderParse.jsonObject(response.body)?["error"] as? String {
        case "authorization_pending": .pending
        case "slow_down": .slowDown
        case "expired_token": .failed("\(provider) device sign-in expired.")
        case "access_denied": .failed(deniedMessage)
        default: .retrying(response) ?? .failed("\(provider) device sign-in failed.")
        }
    }
}

private struct DeviceCode: Decodable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String?
    let verificationURIComplete: String?
    let expiresIn: Int
    let interval: TimeInterval?
    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case expiresIn = "expires_in"
        case interval
    }
}
