import SwiftUI

public extension View {
	/// Native, collapsible system search bar with an optional pinned accessory below it.
	/// (`hasLargeTitle` stays in the signature for existing call sites; the system search
	/// field follows the navigation bar's title style on its own.)
	func pinnedSearch<Accessory: View>(
		text: Binding<String>,
		prompt: String,
		hasLargeTitle: Bool = true,
		@ViewBuilder accessory: () -> Accessory = { EmptyView() }
	) -> some View {
		modifier(NBPinnedSearch(text: text, prompt: prompt, accessory: accessory()))
	}
}

private struct NBPinnedSearch<Accessory: View>: ViewModifier {
	@Binding var text: String
	let prompt: String
	let accessory: Accessory

	private let _isPad = UIDevice.current.userInterfaceIdiom == .pad

	func body(content: Content) -> some View {
		content
			// An empty inset blanks lists on iOS 16, a stack always counts as a view
			.safeAreaInset(edge: .top, spacing: 0) { VStack(spacing: 0) { accessory }.background(Color(.systemBackground)) }
			.searchable(text: $text, placement: _searchPlacement, prompt: prompt)
			.scrollDismissesKeyboard(.immediately)
	}

	private var _searchPlacement: SearchFieldPlacement {
		if #available(iOS 26.0, *) {
			// iOS 26 chooses the native collapsible placement itself (toolbar search
			// on iPhone/iPad) instead of a permanently pinned drawer.
			return .automatic
		}
		return _isPad ? .automatic : .navigationBarDrawer(displayMode: .automatic)
	}
}
