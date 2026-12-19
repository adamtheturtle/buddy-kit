import SwiftUI

/// A single instruction for an unselected detail pane. Keep the keyboard
/// shortcut available to assistive technology without repeating the title.
public struct SelectionPrompt: View {
    private let title: Text
    private let symbol: String
    private let hint: Text
    private let accent: Color

    public init(title: Text, symbol: String, hint: Text, accent: Color = .accentColor) {
        self.title = title
        self.symbol = symbol
        self.hint = hint
        self.accent = accent
    }

    public var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.largeTitle.weight(.medium))
                        .foregroundStyle(accent)
                        .padding(20)
                        .background(accent.opacity(0.10), in: Circle())
                        .accessibilityHidden(true)
                    title
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHint(hint)
                        .help(hint)
                }
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
        }
    }
}

/// Show primary and applied filters at rest. The caller decides which chips
/// to include for each section, so collapsing never changes the filter values.
public struct FilterStrip<Content: View>: View {
    @State private var expanded = false
    private let hasMore: Bool
    private let more: Text
    private let fewer: Text
    private let content: (Bool) -> Content

    public init(
        hasMore: Bool = true,
        more: Text,
        fewer: Text,
        @ViewBuilder content: @escaping (_ expanded: Bool) -> Content
    ) {
        self.hasMore = hasMore
        self.more = more
        self.fewer = fewer
        self.content = content
    }

    public var body: some View {
        FlowLayout {
            content(expanded)
            if hasMore {
                Toggle(isOn: $expanded) {
                    Label {
                        expanded ? fewer : more
                    } icon: {
                        Image(systemName: expanded ? "chevron.up.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                }
                #if !os(tvOS)
                    .toggleStyle(.button)
                #endif
                .buttonStyle(.borderless)
                .touchTarget()
                .help(expanded ? fewer : more)
                .accessibilityIdentifier("filter-disclosure")
            }
        }
    }
}
