//  Detail for a sideloaded app, mirroring SideInstaller's My Apps detail.

import SwiftUI
import NimbleViews

struct SideloadedDetailView: View {
	/// Device-enumerated app, when paired.
	var deviceApp: RustEngine.SideloadedApp?
	/// Local library record, when PPSign signed it here.
	var localApp: Signed?
	/// Optional source icon URL, matching the library row fallback chain.
	var sourceIconURL: URL?
	var onReSign: ((Signed) -> Void)?
	var onDeleteRecord: ((Signed) -> Void)?

	private static let _detailExpiryFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.day, .hour]
		formatter.maximumUnitCount = 2
		return formatter
	}()

	private static let _shortExpiryFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.hour, .minute]
		formatter.maximumUnitCount = 1
		return formatter
	}()

	@Environment(\.dismiss) private var _dismiss

	private var _name: String {
		deviceApp?.name ?? localApp?.name ?? deviceApp?.bundleID ?? .localized("Unknown")
	}

	private var _bundleID: String {
		deviceApp?.bundleID ?? localApp?.identifier ?? ""
	}

	private var _version: String? {
		deviceApp?.version ?? localApp?.version
	}

	private var _expiry: Date? {
		[
			deviceApp?.profileExpiry,
			_bundleID.isEmpty ? nil : ProfileExpiryStore.expiry(for: _bundleID),
			localApp.flatMap { Storage.shared.getCertificate(from: $0)?.expiration },
		]
		.compactMap { $0 }
		.max()
	}

	private var _isAppleIDSigned: Bool {
		if let localApp {
			return localApp.certificate == nil
		}
		let teams = AppleAccountStore.accounts.compactMap(\.teamID)
		return teams.contains(where: { _bundleID.hasSuffix("." + $0) })
			|| (deviceApp?.teamID.map { teams.contains($0) } ?? false)
	}

	private func _detailedExpiryText(for expiry: Date, fallback: String) -> String {
		let now = Date()
		guard expiry > now else { return fallback }
		let interval = expiry.timeIntervalSince(now)
		let raw: String
		if interval >= 86_400 {
			let totalHours = Int(interval / 3_600)
			let days = totalHours / 24
			let hours = totalHours % 24
			raw = Self._detailExpiryFormatter.string(from: DateComponents(day: days, hour: hours))
				?? fallback
		} else {
			raw = Self._shortExpiryFormatter.string(from: now, to: expiry) ?? fallback
		}
		return SelfSignedExpiryStyle.spacingCJKUnits(raw)
	}

	private var _signer: String {
		if let signer = deviceApp?.signerIdentity, !signer.isEmpty {
			return signer
		}
		if let localApp, let cert = Storage.shared.getCertificate(from: localApp) {
			return cert.nickname
				?? Storage.shared.getProvisionFileDecoded(for: cert)?.Name
				?? .localized("Certificate")
		}
		if let account = AppleAccountStore.selected {
			return account.email
		}
		return .localized("Apple ID")
	}

	private var _identityKind: String {
		if localApp != nil {
			return localApp?.certificate == nil
				? .localized("Apple ID")
				: .localized("Certificate")
		}
		let teams = AppleAccountStore.accounts.compactMap(\.teamID)
		if teams.contains(where: { _bundleID.hasSuffix("." + $0) })
			|| (deviceApp?.teamID.map { teams.contains($0) } ?? false) {
			return .localized("Apple ID")
		}
		return .localized("Certificate")
	}

	var body: some View {
		NBList(.localized("Sideloaded App"), displayMode: .inline) {
			Section {
				HStack(spacing: 16) {
					FRInstalledAppIconView(
						bundleID: _bundleID,
						localApp: localApp,
						sourceIconURL: sourceIconURL,
						size: 72,
						cachesIcon: _isAppleIDSigned
					)
					VStack(alignment: .leading, spacing: 4) {
						Text(_name)
							.font(.title3.weight(.semibold))
						Text(_bundleID)
							.font(.footnote)
							.foregroundStyle(.secondary)
							.textSelection(.enabled)
					}
				}
				.padding(.vertical, 4)
			}

			NBSection(.localized("Information")) {
				_row(.localized("Version"), _version ?? .localized("Unknown"))
				_row(.localized("Signed With"), "\(_identityKind) · \(_signer)")
				if let teamID = deviceApp?.teamID {
					_row(.localized("Team"), teamID)
				}
				if let profileName = deviceApp?.profileName {
					_row(.localized("Provisioning Profile"), profileName)
				}
				if let expiry = _expiry {
					HStack {
						Text(.localized("Expires"))
						Spacer()
						let info = expiry.expirationInfo()
						let tint = _isAppleIDSigned
							? SelfSignedExpiryStyle.color(for: expiry)
							: info.color
						let text = _detailedExpiryText(for: expiry, fallback: info.formatted)
						Label(text, systemImage: info.icon)
							.foregroundStyle(tint)
					}
					_row(
						.localized("Expiration Date"),
						expiry.formatted(date: .abbreviated, time: .shortened)
					)
				}
				if let date = localApp?.date {
					_row(
						.localized("Signed"),
						date.formatted(date: .abbreviated, time: .shortened)
					)
				}
			}

			if let localApp {
				Section {
					Button {
						_dismiss()
						onReSign?(localApp)
					} label: {
						Label(.localized("Re-sign"), systemImage: "signature")
					}
					Button(role: .destructive) {
						onDeleteRecord?(localApp)
						_dismiss()
					} label: {
						Label(.localized("Delete Local Record"), systemImage: "trash")
					}
				} footer: {
					Text(.localized("Deleting the local record does not uninstall the app from this device."))
				}
			}
		}
	}

	private func _row(_ title: String, _ value: String) -> some View {
		HStack {
			Text(title)
			Spacer()
			Text(value)
				.foregroundStyle(.secondary)
				.multilineTextAlignment(.trailing)
		}
	}
}
