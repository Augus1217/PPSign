import Foundation
import AltSourceKit
import SwiftUI
import NimbleJSON
import OSLog

// MARK: - Class
final class SourcesViewModel: ObservableObject {
	static let shared = SourcesViewModel()

	typealias RepositoryDataHandler = Result<ASRepository, Error>

	private let _dataService = NBFetchService()

	/// `true` when no load is in progress (idle).
	@Published var isFinished = true
	@Published var sources: [AltSource: ASRepository] = [:]
	/// Last fetch/parse failure for a source, shown by the source's empty state.
	@Published var sourceErrors: [AltSource: String] = [:]

	/// The single in-flight load. All loads are serialized through this.
	private var currentFetchTask: Task<Void, Never>?
	/// Source URLs of the last completed load; skips re-fetching an identical set.
	private var lastLoadedKey: Set<String>?
	private var backgroundTaskManager: BackgroundTaskManager?

	private func key(for sources: [AltSource]) -> Set<String> {
		Set(sources.compactMap { $0.sourceURL?.absoluteString })
	}

	@MainActor
	func sourceID(for repository: ASRepository) -> String? {
		// Lists with hidden or favorite apps pass on filtered copies
		sources.first { $0.value.id == repository.id && $0.value.name == repository.name }?.key.identifier
	}

	@MainActor
	func reload(_ changed: [AltSource]) async {
		for url in changed.compactMap(\.sourceURL) {
			SourceCache.remove(for: url)
		}
		await refreshStale(Storage.shared.getSources())
	}

	@MainActor
	func refreshStale(_ sources: [AltSource]) async {
		if currentFetchTask == nil {
			lastLoadedKey = nil
		}
		await fetchSources(sources)
	}

	/// Loads every source's repository. Concurrent calls are serialized and coalesced.
	@MainActor
	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		await fetchSources(Array(sources), refresh: refresh, batchSize: batchSize)
	}

	@MainActor
	func fetchSources(_ sourcesArray: [AltSource], refresh: Bool = false, batchSize: Int = 4) async {
		let newKey = key(for: sourcesArray)

		// Coalesce: wait out any in-flight load. The task self-clears in its own
		// defer so awaiters exit instead of busy-spinning the main actor (0x8BADF00D).
		while let running = currentFetchTask {
			await running.value
		}

		// Same source set already loaded — skip (pull-to-refresh bypasses this).
		if !refresh, newKey == lastLoadedKey {
			return
		}

		let task = Task {
			defer { self.currentFetchTask = nil }
			await self._performFetch(sourcesArray, key: newKey, force: refresh, batchSize: batchSize)
		}
		currentFetchTask = task
		await task.value
	}

	@MainActor
	private func _performFetch(_ sourcesArray: [AltSource], key: Set<String>, force: Bool, batchSize: Int) async {
		isFinished = false

		// Starting a refresh clears old errors; failures below record fresh ones.
		if sourcesArray.contains(where: { sourceErrors[$0] != nil }) {
			var errors = sourceErrors
			for source in sourcesArray {
				errors.removeValue(forKey: source)
			}
			sourceErrors = errors
		}

		if backgroundTaskManager == nil {
			backgroundTaskManager = BackgroundTaskManager(
				taskName: "SourcesViewModel",
				expirationTitle: .localized("Loading repositories"),
				expirationBody: .localized("Repository loading will continue when you reopen the app")
			)
			backgroundTaskManager?.start()
		}

		defer {
			lastLoadedKey = key
			isFinished = true
			backgroundTaskManager?.stop()
			backgroundTaskManager = nil
		}

		// Read CoreData (AltSource) fields on the main actor — it's not thread-safe.
		struct FetchItem {
			let source: AltSource
			let url: URL
			let headers: [String: String]
			var cachedAt: Date?
		}

		var items: [FetchItem] = sourcesArray.compactMap { source in
			guard let url = source.sourceURL else {
				Logger.misc.error("Source has no URL: \(source.name ?? "Unknown", privacy: .public)")
				return nil
			}
			return FetchItem(
				source: source,
				url: url,
				headers: UserAgentSettings.headers(forSource: source.identifier)
			)
		}

		Logger.misc.info("fetchSources START: \(items.count, privacy: .public) sources")

		let service = _dataService
		// Publish into a working copy cumulatively so `sources` is never blanked mid-load.
		var working: [AltSource: ASRepository] = [:]

		let cacheEnabled = SourceCache.isEnabled

		for item in items {
			working[item.source] = sources[item.source]
		}
		// Drop repos for sources that were removed since the last load.
		let validSources = Set(items.map(\.source))
		if sources.keys.contains(where: { !validSources.contains($0) }) {
			sources = sources.filter { validSources.contains($0.key) }
		}
		if sourceErrors.keys.contains(where: { !validSources.contains($0) }) {
			sourceErrors = sourceErrors.filter { validSources.contains($0.key) }
		}

		func clearErrors(for succeeded: [AltSource]) {
			guard succeeded.contains(where: { self.sourceErrors[$0] != nil }) else { return }
			var errors = self.sourceErrors
			for source in succeeded {
				errors.removeValue(forKey: source)
			}
			self.sourceErrors = errors
		}

		// Assign `sources` only when a batch actually brought new data, once per
		// batch instead of rebuilding the published dictionary unconditionally.
		func publish(_ updates: [(AltSource, ASRepository)]) {
			var copy = self.sources
			var changed = false
			for (source, repo) in updates where copy[source] != repo {
				copy[source] = repo
				changed = true
			}
			for (source, repo) in updates {
				working[source] = repo
			}
			if changed { self.sources = copy }
			// A successful load clears any error previously recorded for that source.
			clearErrors(for: updates.map { $0.0 })
		}

		func publishErrors(_ updates: [(AltSource, String)]) {
			var copy = self.sourceErrors
			var changed = false
			for (source, message) in updates where copy[source] != message {
				copy[source] = message
				changed = true
			}
			if changed { self.sourceErrors = copy }
		}

		if cacheEnabled {
			// Check mtimes first: only fresh cache entries are decoded, stale ones
			// go straight to the network without parsing their old JSON.
			var freshIndices: [Int] = []
			var staleIndices: [Int] = []
			for (index, item) in items.enumerated() {
				let date = SourceCache.modificationDate(for: item.url)
				items[index].cachedAt = date
				if !force, let date, !SourceCache.isStale(date) {
					freshIndices.append(index)
				} else {
					staleIndices.append(index)
				}
			}

			var retryAfterCacheFailure: [Int] = []
			if !freshIndices.isEmpty {
				let decoded: [(Int, Date, ASRepository?)] = await withTaskGroup(of: (Int, Date, ASRepository?).self) { group in
					for index in freshIndices {
						let url = items[index].url
						let date = items[index].cachedAt ?? Date.distantPast
						group.addTask(priority: .userInitiated) {
							guard let hit = SourceCache.data(for: url) else {
								return (index, date, nil)
							}
							do {
								let repo = try ASRepository.decode(from: hit.data, baseURL: url)
								return (index, date, repo)
							} catch {
								Logger.misc.error("Source cache decode FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
								return (index, date, nil)
							}
						}
					}

					var results: [(Int, Date, ASRepository?)] = []
					for await hit in group {
						results.append(hit)
					}
					return results
				}

				var updates: [(AltSource, ASRepository)] = []
				var succeeded: [AltSource] = []
				for (index, _, repo) in decoded {
					let source = items[index].source
					if let repo {
						succeeded.append(source)
						if working[source] == nil {
							working[source] = repo
							updates.append((source, repo))
						}
					} else {
						// Corrupt or outdated cache entries fall back to the network
						// instead of being silently dropped.
						retryAfterCacheFailure.append(index)
					}
				}
				publish(updates)
				clearErrors(for: succeeded)
			}

			let previousItems = items
			items = (staleIndices + retryAfterCacheFailure).sorted().map { previousItems[$0] }
		}

		// Child tasks touch only Sendable values, never the NSManagedObject.
		func fetchItem(_ item: FetchItem, _ index: Int) async -> (Int, ASRepository?, String?) {
			let url = item.url
			let headers = item.headers
			let cacheURL = cacheEnabled ? url : nil
			if let github = GitHubRepositoryRef(url: url) {
				do {
					let (repo, data) = try await GitHubSource.fetchRepository(github)
					if let cacheURL { SourceCache.store(data, for: cacheURL) }
					return (index, repo, nil)
				} catch {
					Logger.misc.error("GitHub source fetch FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
					return (index, nil, normalizedSourceError(error))
				}
			}
			let outcome: (ASRepository?, String?) = await withCheckedContinuation { continuation in
				service.fetch(from: url, headers: headers, onData: { data in
					if let cacheURL { SourceCache.store(data, for: cacheURL) }
				}) { (result: RepositoryDataHandler) in
					switch result {
					case .success(let repo):
						continuation.resume(returning: (repo, nil))
					case .failure(let error):
						Logger.misc.error("Source fetch FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
						continuation.resume(returning: (nil, normalizedSourceError(error)))
					}
				}
			}
			return (index, outcome.0, outcome.1)
		}

		// Bounded sliding window: at most `limit` requests in flight; a finished
		// one immediately lets the next start instead of waiting for its batch.
		let limit = max(1, batchSize)
		let total = items.count
		await withTaskGroup(of: (Int, ASRepository?, String?).self) { group in
			var nextIndex = 0
			while nextIndex < min(limit, total) {
				let index = nextIndex
				nextIndex += 1
				let item = items[index]
				group.addTask { await fetchItem(item, index) }
			}
			var pendingUpdates: [(AltSource, ASRepository)] = []
			var pendingErrors: [(AltSource, String)] = []
			while let (index, repo, error) = await group.next() {
				let source = items[index].source
				if let repo {
					pendingUpdates.append((source, repo))
				} else if let error {
					pendingErrors.append((source, error))
				}
				if nextIndex < total {
					let index = nextIndex
					nextIndex += 1
					let item = items[index]
					group.addTask { await fetchItem(item, index) }
				}
				if pendingUpdates.count + pendingErrors.count >= limit {
					let updates = pendingUpdates
					let errors = pendingErrors
					pendingUpdates.removeAll(keepingCapacity: true)
					pendingErrors.removeAll(keepingCapacity: true)
					await MainActor.run {
						publish(updates)
						publishErrors(errors)
					}
				}
			}
			if !pendingUpdates.isEmpty || !pendingErrors.isEmpty {
				let updates = pendingUpdates
				let errors = pendingErrors
				await MainActor.run {
					publish(updates)
					publishErrors(errors)
				}
			}
		}

		Logger.misc.info("fetchSources DONE: \(working.count, privacy: .public)/\(items.count, privacy: .public) loaded")
	}
}

// MARK: - Error message

/// Turns decoder failures into the same readable text as network failures and
/// keeps unexpected system messages from flooding the empty-state label.
private func normalizedSourceError(_ error: Error) -> String {
	let message: String
	if error is DecodingError {
		message = NBFetchService.NBFetchServiceError.parsingError(error).localizedDescription
	} else {
		message = error.localizedDescription
	}
	let singleLine = message
		.components(separatedBy: .newlines)
		.joined(separator: " ")
		.trimmingCharacters(in: .whitespacesAndNewlines)
	guard singleLine.count > 240 else { return singleLine }
	return String(singleLine.prefix(240)) + "…"
}
