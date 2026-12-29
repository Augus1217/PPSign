//  Persistent thumbnail cache for Apple ID sideloaded app icons.
//
//  Stored in Application Support/SideloadedIcons, outside Documents/Signed,
//  so deleting the local Signed/Imported record (or clearing caches) leaves
//  a Sideloaded row its icon. Oldest-updated files are evicted past `limit`;
//  `prune(keeping:)` drops icons for apps no longer on the device.

import Foundation
import UIKit

enum SideloadedIconCache {
	/// Most icons kept on disk.
	static let limit = 10

	/// Longest side of a stored thumbnail, in pixels: sharp for the 57 pt
	/// row and 72 pt detail icon at 3x, a few KB to a few tens of KB.
	private static let _maxPixelSize: CGFloat = 216

	private static let _directory = URL.applicationSupportDirectory
		.appendingPathComponent("SideloadedIcons", isDirectory: true)

	/// Serializes every disk read/write/eviction so concurrent rows and
	/// refresh/prune passes can't race on the directory.
	private static let _queue = DispatchQueue(label: "app.ppsign.sideloaded-icon-cache", qos: .utility)

	private static let _memory: NSCache<NSString, UIImage> = {
		let cache = NSCache<NSString, UIImage>()
		cache.countLimit = SideloadedIconCache.limit
		return cache
	}()

	// MARK: - Public API

	/// Stores a downscaled PNG for `bundleID` and evicts the oldest files past
	/// `limit`. File work runs on the cache's background queue.
	static func save(image: UIImage, for bundleID: String) {
		guard let stem = _fileStem(for: bundleID) else { return }
		_queue.async {
			let thumbnail = _thumbnail(image)
			guard let data = thumbnail.pngData() else { return }
			let fm = FileManager.default
			do {
				try fm.createDirectory(at: _directory, withIntermediateDirectories: true)
				let url = _fileURL(forStem: stem)
				try data.write(to: url, options: .atomic)
				// Drive LRU ordering from an explicit update time.
				try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
				_memory.setObject(thumbnail, forKey: stem as NSString)
				_evict(protecting: url)
			} catch {
				FileLogger.error("sideloaded icon cache: save \(stem) failed: \(error.localizedDescription)", category: "icons")
			}
		}
	}

	/// Cached icon for `bundleID`, or nil. Call off the main thread: reads
	/// memory first, then the exact file, then a stored key wearing a team
	/// suffix (`<bundleID>.<TeamID>`) for a lookup by the base bundle ID.
	static func image(for bundleID: String) -> UIImage? {
		let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }
		return _queue.sync { () -> UIImage? in
			if let stem = _fileStem(for: trimmed), let cached = _memory.object(forKey: stem as NSString) {
				return cached
			}
			let fm = FileManager.default
			var candidate: URL?
			if let stem = _fileStem(for: trimmed) {
				let url = _fileURL(forStem: stem)
				if fm.fileExists(atPath: url.path) { candidate = url }
			}
			if candidate == nil,
			   let files = try? fm.contentsOfDirectory(
				at: _directory,
				includingPropertiesForKeys: [.contentModificationDateKey],
				options: [.skipsHiddenFiles]
			) {
				// Team-suffixed key for a base bundle ID; newest match wins.
				candidate = files
					.filter {
						$0.pathExtension.lowercased() == "png"
							&& bundleIDMatches($0.deletingPathExtension().lastPathComponent, trimmed)
					}
					.max { _modificationDate($0) < _modificationDate($1) }
			}
			guard let url = candidate, let image = _loadImage(at: url) else { return nil }
			let stem = url.deletingPathExtension().lastPathComponent
			_memory.setObject(image, forKey: stem as NSString)
			// A hit refreshes the entry so LRU keeps icons actually in use.
			try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
			return image
		}
	}

	/// Memory-only lookup for the first render frame; never touches disk.
	static func memoryImage(for bundleID: String) -> UIImage? {
		guard let stem = _fileStem(for: bundleID) else { return nil }
		return _memory.object(forKey: stem as NSString)
	}

	/// Removes one cached icon.
	static func remove(bundleID: String) {
		guard let stem = _fileStem(for: bundleID) else { return }
		_queue.async {
			try? FileManager.default.removeItem(at: _fileURL(forStem: stem))
			_memory.removeObject(forKey: stem as NSString)
		}
	}

	/// Removes cached icons whose app is not in the real device sideloaded
	/// list. Call only after a successful `RustEngine.shared.sideloadedApps()`
	/// (never with a cached list or when the device query failed). A key
	/// matches a kept ID exactly, or with a team suffix on either side so a
	/// just-signed or already-suffixed key is never dropped by mistake.
	static func prune(keeping bundleIDs: Set<String>) {
		_queue.async {
			let fm = FileManager.default
			guard let files = try? fm.contentsOfDirectory(
				at: _directory,
				includingPropertiesForKeys: nil,
				options: [.skipsHiddenFiles]
			) else { return }
			for url in files where url.pathExtension.lowercased() == "png" {
				let stem = url.deletingPathExtension().lastPathComponent
				let installed = bundleIDs.contains(stem)
					|| bundleIDs.contains { bundleIDMatches(stem, $0) || bundleIDMatches($0, stem) }
				guard !installed else { continue }
				try? fm.removeItem(at: url)
				_memory.removeObject(forKey: stem as NSString)
			}
		}
	}

	// MARK: - Helpers

	/// Filesystem-safe file stem for a bundle ID: only ASCII letters, digits,
	/// `.`, `-` and `_` survive, so it can never hold a path separator or
	/// traverse out of the cache directory.
	private static func _fileStem(for bundleID: String) -> String? {
		let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }
		var stem = ""
		stem.reserveCapacity(trimmed.utf8.count)
		for scalar in trimmed.unicodeScalars {
			let value = scalar.value
			let safe = (value >= 48 && value <= 57)   // 0-9
				|| (value >= 65 && value <= 90)       // A-Z
				|| (value >= 97 && value <= 122)      // a-z
				|| value == 45 || value == 46 || value == 95 // - . _
			if safe {
				stem.unicodeScalars.append(scalar)
			} else {
				stem.append("_")
			}
		}
		while stem.hasPrefix(".") { stem.removeFirst() }
		guard !stem.isEmpty else { return nil }
		if stem.utf8.count > 200 { stem = String(stem.prefix(200)) }
		return stem
	}

	private static func _fileURL(forStem stem: String) -> URL {
		_directory.appendingPathComponent(stem).appendingPathExtension("png")
	}

	private static func _thumbnail(_ image: UIImage) -> UIImage {
		let pixelWidth = image.size.width * image.scale
		let pixelHeight = image.size.height * image.scale
		guard pixelWidth > 0, pixelHeight > 0 else { return image }
		let ratio = min(1, _maxPixelSize / max(pixelWidth, pixelHeight))
		let target = CGSize(
			width: max(1, (pixelWidth * ratio).rounded()),
			height: max(1, (pixelHeight * ratio).rounded())
		)
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		format.opaque = false
		return UIGraphicsImageRenderer(size: target, format: format).image { _ in
			image.draw(in: CGRect(origin: .zero, size: target))
		}
	}

	private static func _loadImage(at url: URL) -> UIImage? {
		guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
		return image.preparingForDisplay() ?? image
	}

	private static func _modificationDate(_ url: URL) -> Date {
		(try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
	}

	/// Deletes the oldest-updated PNG files until at most `limit` remain,
	/// never removing the file that was just written.
	private static func _evict(protecting protected: URL) {
		let fm = FileManager.default
		guard let files = try? fm.contentsOfDirectory(
			at: _directory,
			includingPropertiesForKeys: [.contentModificationDateKey],
			options: [.skipsHiddenFiles]
		) else { return }
		let pngs = files.filter { $0.pathExtension.lowercased() == "png" }
		guard pngs.count > limit else { return }
		let protectedPath = protected.standardizedFileURL.path
		var remaining = pngs.count
		let oldestFirst = pngs
			.filter { $0.standardizedFileURL.path != protectedPath }
			.sorted { _modificationDate($0) < _modificationDate($1) }
		for url in oldestFirst where remaining > limit {
			try? fm.removeItem(at: url)
			_memory.removeObject(forKey: url.deletingPathExtension().lastPathComponent as NSString)
			remaining -= 1
		}
	}
}
