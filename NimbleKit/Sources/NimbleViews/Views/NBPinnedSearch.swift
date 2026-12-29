import SwiftUI

public extension View {
	/// iOS 26 drops the glass of the navigation bar's own search field during pushes
	func pinnedSearch<Accessory: View>(
		text: Binding<String>,
		prompt: String,
		hasLargeTitle: Bool = true,
		@ViewBuilder accessory: () -> Accessory = { EmptyView() }
	) -> some View {
		modifier(NBPinnedSearch(text: text, prompt: prompt, hasLargeTitle: hasLargeTitle, accessory: accessory()))
	}
}

private struct NBPinnedSearch<Accessory: View>: ViewModifier {
	@Binding var text: String
	let prompt: String
	let hasLargeTitle: Bool
	let accessory: Accessory

	private let _isPad = UIDevice.current.userInterfaceIdiom == .pad

	func body(content: Content) -> some View {
		if #available(iOS 26.0, *) {
			if _isPad {
				content
					.safeAreaBar(edge: .top, spacing: 0) { VStack(spacing: 0) { accessory } }
					.searchable(text: $text, prompt: prompt)
			} else {
				content
					.modifier(NBTopEdgeStyle(hasLargeTitle: hasLargeTitle))
					.safeAreaBar(edge: .top, spacing: 0) {
						VStack(spacing: 0) {
							NBSearchBar(text: $text, prompt: prompt).padding(.horizontal, 8)
							accessory
						}
					}
					.scrollDismissesKeyboard(.immediately)
			}
		} else {
			content
				// An empty inset blanks lists on iOS 16, a stack always counts as a view
				.safeAreaInset(edge: .top, spacing: 0) { VStack(spacing: 0) { accessory }.background(Color(.systemBackground)) }
				.searchable(text: $text, placement: _isPad ? .automatic : .navigationBarDrawer(displayMode: .always), prompt: prompt)
		}
	}
}

/// A large title sits behind the bar at the top, where the soft edge effect keeps it readable;
/// pages with an inline title keep the default blur so rows do not show through the bar.
/// A fixed style never changes while scrolling, so the bar cannot fight the large title's collapse.
@available(iOS 26.0, *)
private struct NBTopEdgeStyle: ViewModifier {
	let hasLargeTitle: Bool

	@ViewBuilder
	func body(content: Content) -> some View {
		if hasLargeTitle {
			content.scrollEdgeEffectStyle(.soft, for: .top)
		} else {
			content
		}
	}
}

private struct NBSearchBar: UIViewRepresentable {
	@Binding var text: String
	let prompt: String

	func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

	func makeUIView(context: Context) -> UISearchBar {
		let bar = UISearchBar()
		bar.searchBarStyle = .minimal
		bar.autocapitalizationType = .none
		bar.autocorrectionType = .no
		bar.delegate = context.coordinator
		return bar
	}

	func updateUIView(_ bar: UISearchBar, context: Context) {
		context.coordinator.text = $text
		bar.placeholder = prompt
		if bar.text != text { bar.text = text }
	}

	final class Coordinator: NSObject, UISearchBarDelegate {
		var text: Binding<String>

		init(text: Binding<String>) { self.text = text }

		func searchBar(_ bar: UISearchBar, textDidChange query: String) { text.wrappedValue = query }

		func searchBarTextDidBeginEditing(_ bar: UISearchBar) { bar.setShowsCancelButton(true, animated: true) }

		func searchBarTextDidEndEditing(_ bar: UISearchBar) { bar.setShowsCancelButton(false, animated: true) }

		func searchBarSearchButtonClicked(_ bar: UISearchBar) { bar.resignFirstResponder() }

		func searchBarCancelButtonClicked(_ bar: UISearchBar) {
			bar.text = ""
			text.wrappedValue = ""
			bar.resignFirstResponder()
		}
	}
}
