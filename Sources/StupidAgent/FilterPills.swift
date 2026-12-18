// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import SwiftUI

// From stupid social's filter pills (`AccountFilterBar.swift`), which narrow its Search to some networks.

/// A horizontally scrolling row of `FilterPill`s, led by a filter icon in a circle like the clear button's. While any
/// is selected, the clear button floats at the trailing edge, and the row scrolls far enough that the last pill clears
/// it.
///
/// A tap selects one pill in place of the others. A long press adds a pill to the selection instead, and from then on
/// taps add and remove pills, until the clear button (or turning the last one off) ends it. Meanwhile the clear
/// button carries a badge with how many are selected.
struct FilterPillBar<Filter: Hashable, Pills: View>: View {
    @Binding var selection: Set<Filter>
    @State private var isMultipleSelecting = false
    @ScaledMetric(relativeTo: .subheadline) private var clearButtonSize: CGFloat = 20
    /// The clear button's drawn width, including its style's padding, which the trailing margin makes room for.
    @State private var clearButtonWidth: CGFloat = 0

    @ViewBuilder let pills: () -> Pills
    private let edgeMargin: CGFloat = 16
    private let spacing: CGFloat = 8

    var body: some View {
        let isFiltering = !selection.isEmpty

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) {
                filterIcon
                pills()
            }
            .environment(\.isMultipleFilterSelecting, $isMultipleSelecting)
        }
        .contentMargins(.leading, edgeMargin, for: .scrollContent)
        .contentMargins(.trailing, isFiltering ? edgeMargin + clearButtonWidth + spacing : edgeMargin, for: .scrollContent)
        .overlay(alignment: .trailing) {
            if isFiltering {
                clearButton
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { clearButtonWidth = $0 }
                    .padding(.trailing, edgeMargin)
            }
        }
        .padding(.vertical, 6)
        .onChange(of: selection.count, initial: true) { _, count in
            // A selection of several kept from before is still one; an emptied one is single again.
            if count > 1 {
                isMultipleSelecting = true
            } else if count == 0 {
                isMultipleSelecting = false
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private var clearButton: some View {
        styledClearButton
            .overlay(alignment: .topTrailing) {
                if isMultipleSelecting {
                    Text(selection.count, format: .number)
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 6, y: -6)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue(isMultipleSelecting ? "\(selection.count) selected" : "")
    }

    private var styledClearButton: some View {
        circleButton(systemImage: "xmark") {
            selection = []
            isMultipleSelecting = false
        }
        .accessibilityLabel("Clear Filter")
    }

    /// Drawn as a button so its circle is the clear button's, size and glass alike; it does nothing.
    private var filterIcon: some View {
        circleButton(systemImage: "line.3.horizontal.decrease") {}
            .foregroundStyle(.secondary)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// A glass circle on an opaque backing, so it reads over a list scrolling beneath the bar.
    @ViewBuilder
    private func circleButton(systemImage: String, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .frame(width: clearButtonSize, height: clearButtonSize)
        }
        .buttonBorderShape(.circle)
        if #available(iOS 26.0, *) {
            button.buttonStyle(StillGlassButtonStyle(shape: Circle())).background(Color(.systemBackground), in: Circle())
        } else {
            button.buttonStyle(.bordered).tint(.secondary).background(.background, in: Circle())
        }
    }
}

extension EnvironmentValues {
    /// Whether a `FilterPillBar`'s pills add to the selection rather than replace it, set by a long press.
    @Entry var isMultipleFilterSelecting: Binding<Bool> = .constant(false)
}

/// A pill that selects `filter` alone, or toggles it in the selection while its bar selects several, prominent while
/// selected. A long press starts selecting several, with this pill added.
struct FilterPill<Filter: Hashable, Label: View>: View {
    let filter: Filter
    @Binding var selection: Set<Filter>
    @ViewBuilder let label: () -> Label
    @Environment(\.isMultipleFilterSelecting) private var isMultipleSelecting
    /// When a long press last selected this pill. The button's action can also run as the press lifts, which would
    /// undo it, so a tap straight after is ignored; whether it runs varies, so a flag could swallow a later tap.
    @State private var longPressedAt: Date?
    @State private var longPressCount = 0

    var body: some View {
        let isSelected = selection.contains(filter)
        let button = Button {
            if let longPressedAt, Date().timeIntervalSince(longPressedAt) < 1 {
                return
            } else if isMultipleSelecting.wrappedValue {
                if isSelected {
                    selection.remove(filter)
                } else {
                    selection.insert(filter)
                }
            } else {
                selection = isSelected && selection.count == 1 ? [] : [filter]
            }
        } label: {
            HStack(spacing: 6) {
                label()
            }
            .lineLimit(1)
            .font(.subheadline)
        }
        .buttonBorderShape(.capsule)
        .simultaneousGesture(LongPressGesture().onEnded { _ in
            longPressedAt = Date()
            selectSeveral()
        })
        .sensoryFeedback(.selection, trigger: longPressCount)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Select Several") { selectSeveral() }

        if #available(iOS 26.0, *) {
            // Glass, like the search field; on an opaque backing, since where the bar floats over a list glass
            // alone showed the rows' text through the label.
            button
                .buttonStyle(StillGlassButtonStyle(shape: Capsule(), isProminent: isSelected))
                .background(Color(.systemBackground), in: Capsule())
        } else if isSelected {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func selectSeveral() {
        isMultipleSelecting.wrappedValue = true
        selection.insert(filter)
        longPressCount += 1
    }
}

/// Glass that stays still under a finger: `.glass` and `.glassProminent` are interactive glass, which stretches and
/// follows a drag across the pills. Pressed, the label dims instead.
@available(iOS 26.0, *)
struct StillGlassButtonStyle<S: Shape>: ButtonStyle {
    let shape: S
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, shape is Circle ? 6 : 12)
            .padding(.vertical, 6)
            .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.foreground))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .glassEffect(isProminent ? .regular.tint(.accentColor) : .regular, in: shape)
    }
}
#endif
