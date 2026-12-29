import SwiftUI
import UIKit

/// Delegate shared by the source apps table header search bar and the updates overlay search bar,
/// so both behave the same: text syncs to the binding, cancel shows only while editing.
final class SourceSearchBarDelegate: NSObject, UISearchBarDelegate {
    var onTextChange: ((String) -> Void)?

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        onTextChange?(searchText)
    }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        searchBar.setShowsCancelButton(true, animated: true)
    }

    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
        searchBar.setShowsCancelButton(false, animated: true)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        let hadText = !(searchBar.text ?? "").isEmpty
        searchBar.text = ""
        if hadText { onTextChange?("") }
        searchBar.resignFirstResponder()
    }
}

extension UISearchBar {
    /// Minimal-style search bar that sits on the list background without its own chrome.
    nonisolated static func makeSourceSearchBar() -> UISearchBar {
        let searchBar = UISearchBar()
        searchBar.searchBarStyle = .minimal
        searchBar.placeholder = .localized("Search")
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        searchBar.spellCheckingType = .no
        searchBar.returnKeyType = .search
        searchBar.backgroundColor = .clear
        searchBar.backgroundImage = UIImage()
        return searchBar
    }
}

/// SwiftUI wrapper used by the updates overlay, whose list is a SwiftUI `List`.
struct SourceSearchBar: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> SourceSearchBarDelegate {
        SourceSearchBarDelegate()
    }

    func makeUIView(context: Context) -> UISearchBar {
        let searchBar = UISearchBar.makeSourceSearchBar()
        searchBar.delegate = context.coordinator
        context.coordinator.onTextChange = { newText in
            if text != newText { text = newText }
        }
        searchBar.text = text
        return searchBar
    }

    func updateUIView(_ uiView: UISearchBar, context: Context) {
        context.coordinator.onTextChange = { newText in
            if text != newText { text = newText }
        }
        if uiView.text != text {
            uiView.text = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISearchBar, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let height = max(44, uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: width, height: height)
    }
}
