import SwiftUI

public extension View {
	/// Native, collapsible system search bar with an optional pinned accessory below it.
	/// (`hasLargeTitle` stays in the signature for existing call sites; the system search
	/// field follows the navigation bar's title style on its own.)
	func pinnedSearch(
		text: Binding<String>,
		prompt: String,
		hasLargeTitle: Bool = true,
		inSheet: Bool = false
	) -> some View {
		modifier(NBPinnedSearch<EmptyView>(
			text: text,
			prompt: prompt,
			inSheet: inSheet,
			accessory: EmptyView(),
			showsAccessory: false
		))
	}

	func pinnedSearch<Accessory: View>(
		text: Binding<String>,
		prompt: String,
		hasLargeTitle: Bool = true,
		inSheet: Bool = false,
		showsAccessory: Bool = true,
		@ViewBuilder accessory: () -> Accessory
	) -> some View {
		modifier(NBPinnedSearch(
			text: text,
			prompt: prompt,
			inSheet: inSheet,
			accessory: accessory(),
			showsAccessory: showsAccessory
		))
	}
}

private struct NBPinnedSearch<Accessory: View>: ViewModifier {
	@Binding var text: String
	let prompt: String
	let inSheet: Bool
	let accessory: Accessory
	let showsAccessory: Bool

	private let _isPad = UIDevice.current.userInterfaceIdiom == .pad

	func body(content: Content) -> some View {
		content
			.modifier(NBPinnedSearchInset(accessory: accessory, isVisible: _showsInset))
			.searchable(text: $text, placement: _searchPlacement, prompt: prompt)
			.scrollDismissesKeyboard(.immediately)
	}

	/// iOS 16–25 need the inset even when empty (an empty safe area inset blanks the list
	/// there, a stack always counts as a view). On iOS 26 an empty inset only fights the
	/// system search field, so it's attached only for a real accessory.
	private var _showsInset: Bool {
		if #available(iOS 26.0, *) {
			return showsAccessory
		}
		return true
	}

	private var _searchPlacement: SearchFieldPlacement {
		if #available(iOS 26.0, *) {
			// A sheet has no tab bar for .automatic to dock the search field to, which
			// hides it; the navigation bar drawer stays reachable when pulled down.
			if inSheet {
				return .navigationBarDrawer(displayMode: .automatic)
			}
			// iOS 26 chooses the native collapsible placement itself (toolbar search
			// on iPhone/iPad) instead of a permanently pinned drawer.
			return .automatic
		}
		return _isPad ? .automatic : .navigationBarDrawer(displayMode: .automatic)
	}
}

private struct NBPinnedSearchInset<Accessory: View>: ViewModifier {
	let accessory: Accessory
	let isVisible: Bool

	@ViewBuilder
	func body(content: Content) -> some View {
		if isVisible {
			content
				.safeAreaInset(edge: .top, spacing: 0) {
					VStack(spacing: 0) { accessory }.background(Color(.systemBackground))
				}
		} else {
			content
		}
	}
}
