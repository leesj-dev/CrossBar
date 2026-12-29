import Foundation

struct DevinUsageClient: Sendable {
    static let apiServerURL = URL(string: "https://server.codeium.com")!
    static let cloudCompatVersion = "1.108.2"

    var http: any HTTPClient

    func fetchUserStatus(_ tokens: OAuthTokens) async throws -> HTTPResponse {
        let body: [String: Any] = [
            "metadata": [
                "apiKey": tokens.accessToken,
                "ideName": "devin",
                "ideVersion": Self.cloudCompatVersion,
                "extensionName": "devin",
                "extensionVersion": Self.cloudCompatVersion,
                "locale": "en"
            ]
        ]
        return try await http.send(HTTPRequest(
            method: "POST",
            url: Self.apiServerURL.appending(path: "exa.seat_management_pb.SeatManagementService/GetUserStatus"),
            headers: [
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1"
            ],
            body: try JSONSerialization.data(withJSONObject: body),
            timeout: 15
        ))
    }
}
