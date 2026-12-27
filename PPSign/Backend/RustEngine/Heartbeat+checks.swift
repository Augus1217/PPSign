import Foundation
import SideInstallerFFI

/// A way of reaching this device's services without a computer.
enum DeviceRoute: String, Sendable {
	/// Direct lockdown over Wi-Fi or personal hotspot, with a Classic pairing file.
	case direct
	/// The loopback route to the device IP: the RSD tunnel with an RP pairing
	/// file on iOS 17.4+, or the Classic TCP provider on older systems.
	case loopback
}

/// Result of checking one route before using it.
struct RouteCheck: Sendable {
	let route: DeviceRoute
	let isAvailable: Bool
	/// Localized reason the route can't be used; nil when available.
	let reason: String?

	var logText: String {
		isAvailable ? "ok" : "failed(\(reason ?? "unknown"))"
	}
}

/// Routes to try for one connection attempt, in order, with the checks
/// already made for it. Probes are lazy: a route is only checked when it
/// becomes the current candidate, and a check made while preparing an
/// install is reused so the same route isn't probed twice back-to-back.
struct RouteSelection: Sendable {
	/// Routes in try order.
	var order: [DeviceRoute]
	/// Probe results made in this attempt, keyed by route.
	var checks: [DeviceRoute: RouteCheck] = [:]
	/// Localized failure reason per route, for the combined error.
	var directReason: String?
	var loopbackReason: String?

	init(order: [DeviceRoute]) {
		self.order = order
	}

	/// Whether a route has already answered and is still worth connecting.
	var hasAvailableRoute: Bool {
		order.contains { checks[$0]?.isAvailable == true }
	}

	/// Whether the route order was reversed because direct failed here before.
	var preferLoopback: Bool {
		order.first.map { $0 == .loopback } ?? false
	}

	func check(for route: DeviceRoute) -> RouteCheck? {
		checks[route]
	}

	/// Records a probe result; a failed probe also keeps its reason.
	mutating func record(_ check: RouteCheck) {
		checks[check.route] = check
		if !check.isAvailable {
			recordFailure(check.route, reason: check.reason)
		}
	}

	/// Records why a route failed to probe or connect.
	mutating func recordFailure(_ route: DeviceRoute, reason: String?) {
		let text = reason ?? .localized("Not reachable")
		switch route {
		case .direct: directReason = text
		case .loopback: loopbackReason = text
		}
	}

	/// Localized failure reason for `route`, for the combined error.
	func reason(for route: DeviceRoute) -> String {
		let reason: String?
		switch route {
		case .direct: reason = directReason
		case .loopback: reason = loopbackReason
		}
		return reason ?? .localized("Not reachable")
	}

	/// Log summary: `preferLoopback=… direct=… loopback=…`, with `skipped`
	/// for a route that was never probed.
	var logText: String {
		let states = order.map { route in
			"\(route.rawValue)=\(checks[route]?.logText ?? "skipped")"
		}.joined(separator: " ")
		return "preferLoopback=\(preferLoopback) \(states)"
	}
}

// MARK: - Class extension: socket
extension HeartbeatManager {
	/// Check connection to socket/tunnel
	/// - Returns: Tuple for connection status and error message (if any)
	public func checkSocketConnection(timeoutInSeconds: Double = 2.0) -> (isConnected: Bool, error: String?) {
		let socketFD = socket(AF_INET, SOCK_STREAM, 0)
		if socketFD == -1 {
			return (false, "Failed to create socket")
		}
		
		defer {
			close(socketFD)
		}
		
		let flags = fcntl(socketFD, F_GETFL, 0)
		if flags == -1 {
			return (false, "Failed to get socket flags")
		}
		if fcntl(socketFD, F_SETFL, flags | O_NONBLOCK) == -1 {
			return (false, "Failed to set socket to non-blocking mode")
		}
		
		var addr = sockaddr_in()
		memset(&addr, 0, MemoryLayout.size(ofValue: addr))
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = CFSwapInt16HostToBig(port)
		
		guard inet_pton(AF_INET, ipAddress, &addr.sin_addr) == 1 else {
			return (false, "Invalid IP address format")
		}
		
		let connectResult = withUnsafePointer(to: &addr) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
				connect(socketFD, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
			}
		}
		
		if connectResult != 0 {
			if errno != EINPROGRESS {
				return (false, "Failed to connect: \(String(cString: strerror(errno)))")
			}
			
			var writeSet = fd_set()
			__darwin_fd_set(socketFD, &writeSet)
			
			var timeout = timeval()
			timeout.tv_sec = Int(timeoutInSeconds)
			timeout.tv_usec = __darwin_suseconds_t(Int((timeoutInSeconds - Double(timeout.tv_sec)) * 1_000_000))
			
			let selectResult = select(socketFD + 1, nil, &writeSet, nil, &timeout)
			
			if selectResult == 0 {
				return (false, "Connection timed out")
			} else if selectResult == -1 {
				return (false, "Select failed: \(String(cString: strerror(errno)))")
			}
			
			var error: Int32 = 0
			var len = socklen_t(MemoryLayout<Int32>.size)
			if getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &error, &len) == -1 {
				return (false, "Failed to get socket options")
			}
			
			if error != 0 {
				return (false, "Connection failed: \(String(cString: strerror(error)))")
			}
		}
		
		return (true, nil)
	}
	private static func _readClassicPairing(at path: String) -> IdevicePairingFile? {
		guard FileManager.default.fileExists(atPath: path) else { return nil }
		var pairingFile: IdevicePairingFile?
		let error = idevice_pairing_file_read(path, &pairingFile)
		if let error { idevice_error_free(error) }
		guard error == nil, let pairingFile else { return nil }
		return pairingFile
	}

	private static func _readRsdPairing(at path: String) -> RpPairingFileHandle? {
		guard FileManager.default.fileExists(atPath: path) else { return nil }
		var pairingFile: RpPairingFileHandle?
		let error = rp_pairing_file_read(path, &pairingFile)
		if let error { idevice_error_free(error) }
		guard error == nil, let pairingFile else { return nil }
		return pairingFile
	}

	/// Retrieves and reads the Classic pairing file: the Classic slot first,
	/// falling back to the legacy single file.
	/// - Returns: Pointer to pairing file
	func getPairing() -> IdevicePairingFile? {
		for path in [Self.classicPairingFile(), Self.pairingFile()] {
			if let pairingFile = Self._readClassicPairing(at: path) { return pairingFile }
		}
		return nil
	}
	
	/// Retrieves and reads the RP pairing file: the RP slot first, falling back
	/// to the legacy single file.
	func getPairingRsd() -> RpPairingFileHandle? {
		for path in [Self.rsdPairingFile(), Self.pairingFile()] {
			if let pairingFile = Self._readRsdPairing(at: path) { return pairingFile }
		}
		return nil
	}

	/// Whether a Classic lockdown pairing record is available.
	/// On-device pairing writes an rppairing record, which this does not accept.
	static public func hasClassicPairingFile() -> Bool {
		guard let pairing = _readClassicPairing(at: classicPairingFile()) ?? _readClassicPairing(at: pairingFile()) else { return false }
		idevice_pairing_file_free(pairing)
		return true
	}

	/// Whether an RSD pairing record is available.
	/// On-device pairing writes an rppairing record, which only this accepts.
	static public func hasRsdPairingFile() -> Bool {
		guard let pairing = _readRsdPairing(at: rsdPairingFile()) ?? _readRsdPairing(at: pairingFile()) else { return false }
		rp_pairing_file_free(pairing)
		return true
	}

	/// Whether either slot holds a usable pairing record.
	static public func hasAnyPairingFile() -> Bool {
		hasClassicPairingFile() || hasRsdPairingFile()
	}

	/// Whether the file at `path` is a valid Classic pairing record.
	static public func isClassicPairingFile(at path: String) -> Bool {
		guard let pairing = _readClassicPairing(at: path) else { return false }
		idevice_pairing_file_free(pairing)
		return true
	}

	/// Whether the file at `path` is a valid RP pairing record.
	static public func isRsdPairingFile(at path: String) -> Bool {
		guard let pairing = _readRsdPairing(at: path) else { return false }
		rp_pairing_file_free(pairing)
		return true
	}

	/// Whether direct lockdown (Classic pairing over Wi-Fi/hotspot) can be
	/// used right now. Blocks while probing, so call off the main thread.
	func shouldUseDirectLockdown() -> Bool {
		probeDirectRoute().isAvailable
	}

	/// Checks direct lockdown: a Classic pairing file and lockdownd answering
	/// on the best local Wi-Fi/hotspot address. Blocking; call off main.
	func probeDirectRoute() -> RouteCheck {
		guard Self.hasClassicPairingFile() else {
			return RouteCheck(route: .direct, isAvailable: false, reason: .localized("No Classic pairing file"))
		}
		// Direct lockdown dials the local Wi-Fi/hotspot address; cellular has none.
		guard NetworkInterfaces.localAddress != nil else {
			return RouteCheck(route: .direct, isAvailable: false, reason: .localized("No available network interface"))
		}
		let probe = DirectLockdownTransport.probe()
		if probe.isReachable {
			clearDirectRouteFailure()
			return RouteCheck(route: .direct, isAvailable: true, reason: nil)
		}
		recordDirectRouteFailure()
		let reason: String
		if let address = probe.localAddress {
			let detail = probe.errorMessage ?? "Connection failed"
			switch probe.interfaceName {
			case "en0":
				reason = String.localized("Wi-Fi address %@ is unreachable (%@)", arguments: address, detail)
			case "bridge100":
				reason = String.localized("Hotspot address %@ is unreachable (%@)", arguments: address, detail)
			default:
				reason = String.localized("Local network address %@ is unreachable (%@)", arguments: address, detail)
			}
		} else {
			reason = .localized("No available network interface")
		}
		return RouteCheck(route: .direct, isAvailable: false, reason: reason)
	}

	/// Whether the loopback route's pairing prerequisite is met on this
	/// system: an RP pairing file on iOS 17.4+, a Classic one on older systems.
	func hasLoopbackPrerequisite() -> Bool {
		isRsd ? Self.hasRsdPairingFile() : Self.hasClassicPairingFile()
	}

	/// Checks the loopback route: pairing prerequisite and an answer from the
	/// device IP. Blocking; call off the main thread.
	func probeLoopbackRoute() -> RouteCheck {
		if isRsd {
			guard Self.hasRsdPairingFile() else {
				return RouteCheck(route: .loopback, isAvailable: false, reason: .localized("No RP pairing file"))
			}
		} else {
			guard Self.hasClassicPairingFile() else {
				return RouteCheck(route: .loopback, isAvailable: false, reason: .localized("No Classic pairing file"))
			}
		}
		let socket = checkSocketConnection(timeoutInSeconds: 1.0)
		if socket.isConnected {
			return RouteCheck(route: .loopback, isAvailable: true, reason: nil)
		}
		return RouteCheck(
			route: .loopback,
			isAvailable: false,
			reason: String.localized(
				"Device address %@ is unreachable (%@)",
				arguments: ipAddress, socket.error ?? "Connection failed"
			)
		)
	}

	/// Probes one route. A direct probe also updates the remembered network
	/// outcome: reachable clears the remembered failure, unreachable records it.
	func probeRoute(_ route: DeviceRoute) -> RouteCheck {
		switch route {
		case .direct: probeDirectRoute()
		case .loopback: probeLoopbackRoute()
		}
	}

	/// Routes to try for one connection attempt: loopback first when direct
	/// failed on this same local network before, direct first otherwise.
	func routeOrder() -> [DeviceRoute] {
		shouldPreferLoopbackForCurrentNetwork() ? [.loopback, .direct] : [.direct, .loopback]
	}

	/// Probes routes in preference order and stops at the first one that
	/// answers, so the fallback route is never probed when the preferred
	/// route works. Blocking; call off the main thread.
	func selectRoute() -> RouteSelection {
		var selection = RouteSelection(order: routeOrder())
		for route in selection.order {
			let check = probeRoute(route)
			selection.record(check)
			if check.isAvailable { break }
		}
		return selection
	}

	/// Whether direct lockdown failed on this exact local network before,
	/// so loopback should be tried first.
	func shouldPreferLoopbackForCurrentNetwork() -> Bool {
		guard let key = Self._directNetworkKey() else { return false }
		directRouteMemoryLock.lock()
		defer { directRouteMemoryLock.unlock() }
		return directFailedNetworkKey == key
	}

	/// Remembers that direct lockdown couldn't reach the device on the
	/// current local network (probe or connect failure). Ignored without a
	/// local network address.
	func recordDirectRouteFailure() {
		guard let key = Self._directNetworkKey() else { return }
		directRouteMemoryLock.lock()
		directFailedNetworkKey = key
		directRouteMemoryLock.unlock()
	}

	/// Forgets the remembered direct failure because direct reached the device.
	func clearDirectRouteFailure() {
		directRouteMemoryLock.lock()
		directFailedNetworkKey = nil
		directRouteMemoryLock.unlock()
	}

	/// Key for the local network direct lockdown dials: interface and address,
	/// so switching between Wi-Fi and hotspot starts fresh.
	private static func _directNetworkKey() -> String? {
		guard let interface = DirectLockdownTransport.bestInterface() else { return nil }
		return "\(interface.name):\(interface.address)"
	}

	/// User-facing error listing why each route failed.
	static func routeFailureMessage(direct: String, loopback: String) -> String {
		String.localized(
			"Couldn't connect to this device. Neither route worked:\n· Direct Lockdown (No VPN): %@\n· Loopback: %@",
			arguments: direct, loopback
		)
	}
}
