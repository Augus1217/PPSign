import Foundation
import SwiftUI

// Evidently, every repo is silly, they all have slightly different formats :c
// only altstore repo (ofc) has the correct format.
// we're going to use a defensive approach and try to parse many repos.

public extension CodingUserInfoKey {
	/// Base URL of the source being decoded; relative links resolve against it.
	static let sourceBaseURL = CodingUserInfoKey(rawValue: "PPSign.sourceBaseURL")!
}

public extension ASRepository {
	/// Decodes a repository while resolving relative URLs against `baseURL`.
	static func decode(from data: Data, baseURL: URL?) throws -> ASRepository {
		let decoder = JSONDecoder()
		if let baseURL {
			decoder.userInfo[.sourceBaseURL] = baseURL
		}
		return try decoder.decode(ASRepository.self, from: data)
	}
}

// MARK: - Lenient decoding helpers

/// Wraps an element so one bad entry in an array becomes `nil` instead of
/// failing the whole array.
private struct LossyDecode<T: Decodable>: Decodable {
	let value: T?

	init(from decoder: any Decoder) throws {
		value = try? T(from: decoder)
	}
}

private enum ASDecode {
	static func value<K: CodingKey, T: Decodable>(
		_ type: T.Type,
		in container: KeyedDecodingContainer<K>,
		forKey key: K
	) -> T? {
		do {
			return try container.decodeIfPresent(type, forKey: key)
		} catch {
			return nil
		}
	}

	static func lossyArray<K: CodingKey, T: Decodable>(
		_ type: T.Type,
		in container: KeyedDecodingContainer<K>,
		forKey key: K
	) -> [T]? {
		guard let wrapped = value([LossyDecode<T>].self, in: container, forKey: key) else {
			return nil
		}
		return wrapped.compactMap(\.value)
	}

	static func url<K: CodingKey>(
		in container: KeyedDecodingContainer<K>,
		forKey key: K,
		baseURL: URL?
	) -> URL? {
		guard let raw = value(String.self, in: container, forKey: key) else { return nil }
		return resolveURL(raw, baseURL: baseURL)
	}

	static func resolveURL(_ string: String?, baseURL: URL?) -> URL? {
		guard let string else { return nil }
		let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }
		if let absolute = URL(string: trimmed), absolute.scheme != nil {
			return absolute
		}
		if let baseURL {
			return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
		}
		return URL(string: trimmed)
	}

	private static let maxInt64Exclusive = 9_223_372_036_854_775_808.0 // 2^63
	private static let maxUInt64Exclusive = 18_446_744_073_709_551_616.0 // 2^64

	static func sizeInt64<K: CodingKey>(
		in container: KeyedDecodingContainer<K>,
		forKey key: K
	) -> Int64? {
		guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else {
			return nil
		}
		if let uint = try? container.decode(UInt64.self, forKey: key) {
			return uint <= UInt64(Int64.max) ? Int64(uint) : nil
		}
		if let int = try? container.decode(Int64.self, forKey: key) {
			return int >= 0 ? int : nil
		}
		if let double = try? container.decode(Double.self, forKey: key) {
			return int64(from: double)
		}
		if let string = try? container.decode(String.self, forKey: key) {
			let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { return nil }
			if let int = Int64(trimmed) {
				return int >= 0 ? int : nil
			}
			if let uint = UInt64(trimmed) {
				return uint <= UInt64(Int64.max) ? Int64(uint) : nil
			}
			if let double = Double(trimmed) {
				return int64(from: double)
			}
		}
		return nil
	}

	static func sizeUInt<K: CodingKey>(
		in container: KeyedDecodingContainer<K>,
		forKey key: K
	) -> UInt? {
		guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else {
			return nil
		}
		if let uint = try? container.decode(UInt64.self, forKey: key) {
			return UInt(exactly: uint)
		}
		if let int = try? container.decode(Int64.self, forKey: key) {
			return int >= 0 ? UInt(int) : nil
		}
		if let double = try? container.decode(Double.self, forKey: key) {
			return uint(from: double)
		}
		if let string = try? container.decode(String.self, forKey: key) {
			let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { return nil }
			if let int = Int64(trimmed) {
				return int >= 0 ? UInt(int) : nil
			}
			if let uint = UInt64(trimmed) {
				return UInt(exactly: uint)
			}
			if let double = Double(trimmed) {
				return uint(from: double)
			}
		}
		return nil
	}

	private static func int64(from double: Double) -> Int64? {
		guard double.isFinite, double >= 0, double < maxInt64Exclusive else { return nil }
		return Int64(exactly: double.rounded(.towardZero))
	}

	private static func uint(from double: Double) -> UInt? {
		guard double.isFinite, double >= 0, double < maxUInt64Exclusive else { return nil }
		return UInt(exactly: double.rounded(.towardZero))
	}
}

// MARK: - Screenshots

/// One screenshot entry: either a URL string or an object with `imageURL`/`url`.
private struct ScreenshotEntry: Decodable {
	let value: String?

	private enum CodingKeys: String, CodingKey {
		case imageURL
		case url
	}

	init(from decoder: any Decoder) throws {
		let single = try decoder.singleValueContainer()
		if let string = try? single.decode(String.self) {
			self.value = string
			return
		}
		if let container = try? decoder.container(keyedBy: CodingKeys.self) {
			self.value = (try? container.decodeIfPresent(String.self, forKey: .imageURL))
				?? (try? container.decodeIfPresent(String.self, forKey: .url))
		} else {
			self.value = nil
		}
	}
}

private enum FlexibleScreenshots {
	static func urls(from decoder: any Decoder, baseURL: URL?) -> [URL] {
		if let entries = try? [ScreenshotEntry](from: decoder) {
			return resolve(entries, baseURL: baseURL)
		}
		if let grouped = try? [String: LossyDecode<[ScreenshotEntry]>](from: decoder) {
			var result: [URL] = []
			for name in ["iphone", "ipad"] {
				if let entries = grouped.first(where: { $0.key.lowercased() == name })?.value.value {
					result.append(contentsOf: resolve(entries, baseURL: baseURL))
				}
			}
			return result
		}
		return []
	}

	static func resolve(_ entries: [ScreenshotEntry], baseURL: URL?) -> [URL] {
		entries.compactMap { entry in
			ASDecode.resolveURL(entry.value, baseURL: baseURL)
		}
	}
}

private struct FlexibleScreenshotList: Decodable {
	let urls: [URL]

	init(from decoder: any Decoder) throws {
		let baseURL = decoder.userInfo[.sourceBaseURL] as? URL
		self.urls = FlexibleScreenshots.urls(from: decoder, baseURL: baseURL)
	}
}

// MARK: - Repository

public struct ASRepository: Sendable, Decodable, Hashable, Identifiable {
	// Core data
	public var id: String?
	public var name: String?

	// descriptive fields
	public var subtitle: String?
	public var description: String?
	public var website: URL?
	public var iconURL: URL?
	public var headerURL: URL?
	public var tintColor: Color?

	// special fields
	public var patreonURL: URL?
	public var userInfo: UserInfo?

	// apps, news etc.
	public var apps: [App]
	public var featuredApps: [App.ID]?
	public var news: [News]?

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		let baseURL = decoder.userInfo[.sourceBaseURL] as? URL
		self.id = ASDecode.value(String.self, in: container, forKey: .id)
		self.name = ASDecode.value(String.self, in: container, forKey: .name)

		self.subtitle = ASDecode.value(String.self, in: container, forKey: .subtitle)
		self.description = ASDecode.value(String.self, in: container, forKey: .description)
		self.website = ASDecode.url(in: container, forKey: .website, baseURL: baseURL)
		self.iconURL = ASDecode.url(in: container, forKey: .iconURL, baseURL: baseURL)
		self.headerURL = ASDecode.url(in: container, forKey: .headerURL, baseURL: baseURL)
		self.tintColor = ASDecode.value(Color.self, in: container, forKey: .tintColor)
		self.patreonURL = ASDecode.url(in: container, forKey: .patreonURL, baseURL: baseURL)
		self.userInfo = ASDecode.value(UserInfo.self, in: container, forKey: .userInfo)

		let decodedApps = ASDecode.lossyArray(App.self, in: container, forKey: .apps) ?? []

		// AltStore PAL apps are not supported; keep surfacing that specific error
		// even though individual malformed apps are now skipped.
		if let palApp = decodedApps.first(where: {
			!($0.marketplaceID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
		}) {
			throw NSError(
				domain: "FeatherSources",
				code: 112789,
				userInfo: [NSLocalizedDescriptionKey: "AltStore PAL repositories aren't supported: \(palApp.id ?? "")"]
			)
		}

		guard !decodedApps.isEmpty else {
			throw NSError(
				domain: "FeatherSources",
				code: 44521,
				userInfo: [
					NSLocalizedDescriptionKey: "This source does not contain any apps."
				]
			)
		}

		self.apps = decodedApps

		if let featured = ASDecode.lossyArray(String.self, in: container, forKey: .featuredApps) {
			self.featuredApps = featured.map { Optional($0) }
		} else {
			self.featuredApps = []
		}
		self.news = ASDecode.lossyArray(News.self, in: container, forKey: .news) ?? []
	}

	public enum CodingKeys: String, CodingKey {
		case id = "identifier"
		case name,
			 subtitle,
			 description,
			 website,
			 patreonURL,
			 userInfo,
			 iconURL,
			 headerURL,
			 tintColor,
			 apps,
			 featuredApps,
			 news
	}
	
	public var currentIconURL: URL? {
		iconURL ?? apps.first?.iconURL
	}

}

// MARK: - App

extension ASRepository {
	public struct App: Sendable, Decodable, Hashable, Identifiable {
		public var uuid = UUID()
		
		public var id: String?
		public var name: String?

		public var subtitle: String?
		public var description: String?

		public var developer: String?

		public var versions: [Version]?

		public var version: String?

		public var versionDate: DateParsed?
		
		public var date: DateParsed?

		public var versionDescription: String?

		public var downloadURL: URL?

		public var localizedDescription: String?

		public var iconURL: URL?

		public var tintColor: Color?

		public var size: Int64?

		public var category: String?

		public var beta: Bool?

		public var permissions: [Permission]?

		public var appPermissions: AppPermissions?

		public var screenshots: Screenshots?

		public var screenshotURLs: [URL]?
		
		public var marketplaceID: String?

		public struct Screenshots: Decodable, Hashable, Sendable {
			public var iPhone: [URL]?
			public var iPad: [URL]?

			public init(from decoder: any Decoder) throws {
				// theres a bunch of ways this shit can be formatted
				// 1. an array of urls (strings)
				// 2. an array of dictionaries that contain imageURL or url
				// 3. a mix of 1 and 2, having urls or dictionaries
				// 4. a dictionary with properties for iphone and ipad, which are arrays of above types

				let baseURL = decoder.userInfo[.sourceBaseURL] as? URL

				if let entries = try? [ScreenshotEntry](from: decoder) {
					self.iPhone = FlexibleScreenshots.resolve(entries, baseURL: baseURL)
					self.iPad = []
					return
				}
				if let grouped = try? [String: LossyDecode<[ScreenshotEntry]>](from: decoder) {
					func list(_ name: String) -> [URL] {
						guard
							let entries = grouped.first(where: { $0.key.lowercased() == name })?.value.value
						else {
							return []
						}
						return FlexibleScreenshots.resolve(entries, baseURL: baseURL)
					}
					self.iPhone = list("iphone")
					self.iPad = list("ipad")
					return
				}
				self.iPhone = []
				self.iPad = []
			}

			public enum CodingKeys: String, CodingKey {
				case iPhone = "iphone"
				case iPad = "ipad"
				case url
			}
		}

		public init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			let baseURL = decoder.userInfo[.sourceBaseURL] as? URL
			self.id = ASDecode.value(String.self, in: container, forKey: .id)
			self.name = ASDecode.value(String.self, in: container, forKey: .name)

			self.subtitle = ASDecode.value(String.self, in: container, forKey: .subtitle)
			self.description = ASDecode.value(String.self, in: container, forKey: .description)

			self.developer = ASDecode.value(String.self, in: container, forKey: .developer)

			self.versions = ASDecode.lossyArray(Version.self, in: container, forKey: .versions)

			self.version = ASDecode.value(String.self, in: container, forKey: .version)

			self.versionDate = ASDecode.value(DateParsed.self, in: container, forKey: .versionDate)
			self.date = ASDecode.value(DateParsed.self, in: container, forKey: .date)

			self.versionDescription = ASDecode.value(String.self, in: container, forKey: .versionDescription)

			self.downloadURL = ASDecode.url(in: container, forKey: .downloadURL, baseURL: baseURL)

			self.localizedDescription = ASDecode.value(String.self, in: container, forKey: .localizedDescription)

			self.iconURL = ASDecode.url(in: container, forKey: .iconURL, baseURL: baseURL)

			self.tintColor = ASDecode.value(Color.self, in: container, forKey: .tintColor)

			self.size = ASDecode.sizeInt64(in: container, forKey: .size)

			self.category = ASDecode.value(String.self, in: container, forKey: .category)

			self.beta = ASDecode.value(Bool.self, in: container, forKey: .beta) ?? false

			self.permissions = ASDecode.lossyArray(Permission.self, in: container, forKey: .permissions)
			self.appPermissions = ASDecode.value(AppPermissions.self, in: container, forKey: .appPermissions)

			self.screenshots = ASDecode.value(Screenshots.self, in: container, forKey: .screenshots)

			self.screenshotURLs = ASDecode.value(FlexibleScreenshotList.self, in: container, forKey: .screenshotURLs)?.urls

			self.marketplaceID = ASDecode.value(String.self, in: container, forKey: .marketplaceID)
		}

		public enum CodingKeys: String, CodingKey {
			case id = "bundleIdentifier"
			case name, subtitle, description
			case developer = "developerName"
			case versions, version, versionDate, date, versionDescription, downloadURL,
				localizedDescription, iconURL, tintColor, size, category, beta
			case permissions, appPermissions
			case screenshots, screenshotURLs
			case marketplaceID
		}
		
		public var currentAppVersion: Version? {
			versions?.first
		}
		
		public var currentName: String {
			var name = [name, id]
				.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
				.first { !$0.isEmpty } ?? "Unknown"
			
			if let id, id.hasSuffix("Beta") {
				name += " (BETA)"
			}
			
			return name
		}
		
		public var currentVersion: String? {
			currentAppVersion?.version ?? version
		}
		
		public var currentDownloadUrl: URL? {
			currentAppVersion?.downloadURL ?? downloadURL
		}
		
		public var currentDate: DateParsed? {
			currentAppVersion?.date ?? versionDate ?? date
		}
		
		public var currentDescription: String? {
			subtitle ?? localizedDescription
		}
		
		// "UNIQUE" hahaha
		public var currentUniqueId: String {
			"\(id ?? uuid.uuidString).\(downloadURL?.absoluteString ?? uuid.uuidString)"
		}

		public struct Version: Decodable, Hashable, Identifiable, Comparable, Sendable {
			public var id: String { version + (build ?? "") }
			public var version: String
			public var build: String?
			public var date: DateParsed?
			public var localizedDescription: String?
			public var downloadURL: URL?
			public var size: UInt?
			public var minOSVersion: OSVersion?

			public init(from decoder: any Decoder) throws {
				let container = try decoder.container(keyedBy: CodingKeys.self)
				let baseURL = decoder.userInfo[.sourceBaseURL] as? URL
				self.version = try container.decode(String.self, forKey: .version)
				self.build =
					ASDecode.value(String.self, in: container, forKey: .build)
					?? ASDecode.value(Int64.self, in: container, forKey: .build).map { String($0) }
					?? ASDecode.value(String.self, in: container, forKey: .buildNumber)
					?? ASDecode.value(Int64.self, in: container, forKey: .buildNumber).map { String($0) }
				self.date = ASDecode.value(DateParsed.self, in: container, forKey: .date)
				self.localizedDescription =
					ASDecode.value(String.self, in: container, forKey: .localizedDescription)
				self.downloadURL = ASDecode.url(in: container, forKey: .downloadURL, baseURL: baseURL)
				self.size = ASDecode.sizeUInt(in: container, forKey: .size)
				self.minOSVersion = ASDecode.value(OSVersion.self, in: container, forKey: .minOSVersion)
			}

			static public func < (lhs: Self, rhs: Self) -> Bool {
				// compare id
				lhs.id < rhs.id
			}

			public enum CodingKeys: String, CodingKey {
				case version
				case build = "buildVersion"
				case buildNumber
				case date, localizedDescription, downloadURL, size, minOSVersion
			}
		}
	}
}

// MARK: - News

extension ASRepository {
	public struct News: Sendable, Decodable, Hashable, Identifiable {
		public var id: String
		public var title: String
		public var caption: String
		public var tintColor: Color?
		public var imageURL: URL?
		public var url: URL?
		public var appID: App.ID?
		public var date: DateParsed?
		public var notify: Bool

		public init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			let baseURL = decoder.userInfo[.sourceBaseURL] as? URL
			self.id = try container.decode(String.self, forKey: .id)
			self.title = try container.decode(String.self, forKey: .title)
			self.caption = try container.decode(String.self, forKey: .caption)
			self.tintColor = ASDecode.value(Color.self, in: container, forKey: .tintColor)
			self.imageURL = ASDecode.url(in: container, forKey: .imageURL, baseURL: baseURL)
			self.url = ASDecode.url(in: container, forKey: .url, baseURL: baseURL)
			self.appID = ASDecode.value(App.ID.self, in: container, forKey: .appID)
			self.date = ASDecode.value(DateParsed.self, in: container, forKey: .date)
			self.notify = ASDecode.value(Bool.self, in: container, forKey: .notify) ?? false
		}

		public enum CodingKeys: String, CodingKey {
			case id = "identifier"
			case title, caption, tintColor, imageURL, url, appID, date, notify
		}
	}
}

extension ASRepository {
	public struct Permission: Decodable, Hashable, Sendable {
		public var type: String
		public var usageDescription: String
	}
}

extension ASRepository {
	public struct AppPermissions: Decodable, Hashable, Sendable {
		public var entitlements: [Entitlement]?
		public var privacy: [Privacy]?

		public struct Entitlement: Decodable, Hashable, Sendable {
			public var name: String

			public init(from decoder: any Decoder) throws {
				let container = try decoder.singleValueContainer()
				self.name = try container.decode(String.self)
			}
		}

		public struct Privacy: Decodable, Hashable, Sendable {
			public var name: String
			public var usageDescription: String
		}

		public struct PrivacyDictionary: Decodable, Hashable, Sendable {
			private var _permissions: [String: String]
			
			public var privacyArray: [Privacy] {
				_permissions.map { Privacy(name: $0.key, usageDescription: $0.value) }
			}
			
			public init(from decoder: any Decoder) throws {
				let container = try decoder.singleValueContainer()
				self._permissions = try container.decode([String: String].self)
			}
		}

		public init(from decoder: any Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			self.entitlements = ASDecode.lossyArray(Entitlement.self, in: container, forKey: .entitlements)
			// some people are silly and are using empty dictionaries instead of empty arrays so lets ignore decoding errors
			if let privacy = ASDecode.lossyArray(Privacy.self, in: container, forKey: .privacy) {
				self.privacy = privacy
			} else if let privacyDict = ASDecode.value(PrivacyDictionary.self, in: container, forKey: .privacy) {
				// lets not ignore the silly people
				self.privacy = privacyDict.privacyArray
			} else {
				self.privacy = nil
			}
		}

		public enum CodingKeys: String, CodingKey {
			case entitlements
			case privacy
		}
	}
}

extension ASRepository {
	public struct UserInfo: Decodable, Hashable, Sendable {
		public var patreonAccessToken: String?
	}
}

// MARK: - DateParsed

// everyone keeps using different formats for dates, even altstore

// taken from meret
public struct DateParsed: Codable, Equatable, Hashable, Comparable, Sendable {
	public let date: Date
	public let rawDate: RawDate
	
	public enum RawDate: Decodable, Hashable, Sendable {
		case number(Double)
		case string(String)
	}
	
	// ISO8601 formatters (more accurate for machine-generated dates)
	private static let isoFormatters: [ISO8601DateFormatter] = [
		{
			let formatter = ISO8601DateFormatter()
			formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
			return formatter
		}(),
		{
			let formatter = ISO8601DateFormatter()
			formatter.formatOptions = [.withInternetDateTime]
			return formatter
		}()
	]
	
	// legacy formatters
	private static let formatters: [DateFormatter] = {
		let locale = Locale(identifier: "en_US_POSIX")
		let tz = TimeZone(secondsFromGMT: 0)
		
		return [
			"yyyy-MM-dd'T'HH:mm:ss.SSSZ",
			"yyyy-MM-dd'T'HH:mm:ssZ",
			"yyyy-MM-dd'T'HH:mm:ss",
			"yyyy-MM-dd'T'HH:mm",
			"yyyy-MM-dd",
			"EEE, dd MMM yyyy HH:mm:ss zzz", // RFC1123
			"EEE MMM dd HH:mm:ss Z yyyy",    // Twitter
			"yyyy-MM-dd HH:mm:ss",
		].map {
			let formatter = DateFormatter()
			formatter.dateFormat = $0
			formatter.locale = locale
			formatter.timeZone = tz
			return formatter
		}
	}()
	
	public init(from decoder: Decoder) throws {
		let container = try decoder.singleValueContainer()
		
		// prevent nil
		if container.decodeNil() {
			throw DecodingError.valueNotFound(
				Date.self,
				.init(
					codingPath: decoder.codingPath,
					debugDescription: "Found nil for date. Mark the date optional."
				)
			)
		}
		
		if let timestamp = try? container.decode(Double.self) {
			self.date = Date(timeIntervalSince1970: timestamp)
			self.rawDate = .number(timestamp)
			return
		}
		
		// string formats
		let dateString = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines)
		self.rawDate = .string(dateString)
		
		// Most repos write plain days, the formatters below only get there after six misses
		if dateString.utf8.count == 10, let day = try? Date(dateString, strategy: .iso8601.year().month().day()) {
			self.date = day
			return
		}

		// ISO8601 formatters
		for formatter in Self.isoFormatters {
			if let date = formatter.date(from: dateString) {
				self.date = date
				return
			}
		}
		
		// legacy formatters
		for formatter in Self.formatters {
			if let date = formatter.date(from: dateString) {
				self.date = date
				return
			}
		}
		
		// numeric timestamp string
		if let timestamp = Double(dateString) {
			self.date = Date(timeIntervalSince1970: timestamp)
			return
		}
		
		throw DecodingError.dataCorruptedError(
			in: container,
			debugDescription: "Failed to decode date from: \(dateString)"
		)
	}
	
	public func encode(to encoder: Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(date)
	}
	
	public static func == (lhs: Self, rhs: Self) -> Bool {
		lhs.date == rhs.date
	}
	
	public static func < (lhs: Self, rhs: Self) -> Bool {
		lhs.date < rhs.date
	}
}


public struct OSVersion: Decodable, Hashable, CustomStringConvertible, Sendable {
	public var description: String {
		return "\(majorVersion).\(minorVersion).\(patchVersion)"
	}

	public var majorVersion: UInt
	public var minorVersion: UInt
	public var patchVersion: UInt

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		let versionString = try container.decode(String.self)

		let components = versionString.split(separator: ".").compactMap { UInt($0) }

		self.majorVersion = components[safe: 0] ?? 0
		self.minorVersion = components[safe: 1] ?? 0
		self.patchVersion = components[safe: 2] ?? 0
	}
}
