// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import SwiftUI

/// Whether the iPhone app is running on a Mac.
let isOnMac = ProcessInfo.processInfo.isiOSAppOnMac

/// What the app calls the device it runs on: "iPhone", "iPad" or "Mac" (where the app runs with the iPad's idiom).
@MainActor let deviceName = isOnMac ? "Mac" : UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
/// The device's SF Symbol.
@MainActor let deviceSymbol = isOnMac ? "laptopcomputer" : UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

extension View {
    /// `.searchable`, except on a Mac, where opening UIKit's search crashes the app (its presentation asks for the
    /// main screen's bounds, which an iPhone app on a Mac doesn't have): there it's a field above the content.
    @ViewBuilder func searchField(text: Binding<String>, prompt: String, alwaysShown: Bool = false) -> some View {
        if isOnMac {
            safeAreaInset(edge: .top, spacing: 0) { MacSearchField(text: text, prompt: prompt) }
        } else if alwaysShown {
            searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        } else {
            searchable(text: text, prompt: prompt)
        }
    }
}

private struct MacSearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary, in: .rect(cornerRadius: 10))
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
    }
}
#endif
