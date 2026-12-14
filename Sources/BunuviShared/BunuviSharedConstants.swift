import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

public enum BunuviSharedConstants {
    public static let appGroupIdentifier = "group.com.bunuvi.shared"
    public static let urlScheme = "bunuvi"
    public static let dictateHost = "dictate"
    public static let darwinResultNotification = "dev.elyager.bunuvi.handoff.result"
    public static let darwinStatusNotification = "dev.elyager.bunuvi.handoff.status"

    public static func dictateURL(
        requestID: UUID,
        languageCode: String? = nil,
        returnScheme: String? = nil
    ) -> URL {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = dictateHost
        var items = [URLQueryItem(name: "request", value: requestID.uuidString)]
        if let languageCode, !languageCode.isEmpty {
            items.append(URLQueryItem(name: "lang", value: languageCode))
        }
        if let returnScheme, !returnScheme.isEmpty {
            items.append(URLQueryItem(name: "return", value: returnScheme))
        }
        components.queryItems = items
        return components.url!
    }

    public struct ParsedDictateURL: Equatable, Sendable {
        public let requestID: UUID
        public let languageCode: String?
        public let returnScheme: String?
    }

    public static func parseDictateURL(_ url: URL) -> ParsedDictateURL? {
        guard url.scheme?.lowercased() == urlScheme,
              url.host?.lowercased() == dictateHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let items = components.queryItems ?? []
        guard let rawRequest = items.first(where: { $0.name == "request" })?.value,
              let requestID = UUID(uuidString: rawRequest) else {
            return nil
        }
        let languageCode = items.first(where: { $0.name == "lang" })?.value
        let returnScheme = items.first(where: { $0.name == "return" })?.value
        return ParsedDictateURL(
            requestID: requestID,
            languageCode: languageCode,
            returnScheme: returnScheme
        )
    }
}

public enum BunuviDarwinNotifier {
    public static func post(name: String) {
        #if canImport(CoreFoundation)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
        #endif
    }
}
