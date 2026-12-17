import SwiftUI

/// Where iPhone Duo's fold crosses a view. The fold runs down the middle of
/// the open inner display; buttons resting in it are hard to tap once the
/// device is partly folded, so wide layouts split or step aside around it.
/// Elsewhere (and when built with an SDK before iOS 27.1) there is no fold.
enum FoldGeometry {
    /// The vertical fold in the proxy's coordinate space, margins included.
    /// `includeInactive` also returns it while the device lies flat, when
    /// its width is zero but its position still marks the crease.
    static func verticalFold(in proxy: GeometryProxy, includeInactive: Bool) -> CGRect? {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            let regions = proxy.reservedRegions(kind: .division, options: includeInactive ? .includeInactive : [])
            return regions
                .map(\.frame)
                .first { $0.height > 0 && $0.height >= $0.width && $0.minX > 0 && $0.maxX < proxy.size.width }
        }
        #endif
        return nil
    }
}

/// Two side-by-side columns with the fold, or a plain gutter, between them.
struct ColumnSplit: Equatable {
    var leading: CGFloat
    var gap: CGFloat
    var trailing: CGFloat

    static let minimumGap: CGFloat = 24

    /// Nil when the width can't hold two columns of `minimumColumn`.
    init?(proxy: GeometryProxy, minimumColumn: CGFloat) {
        let width = proxy.size.width
        var start = width / 2
        var end = width / 2
        if let fold = FoldGeometry.verticalFold(in: proxy, includeInactive: true) {
            start = fold.minX
            end = fold.maxX
        }
        if end - start < Self.minimumGap {
            let middle = (start + end) / 2
            start = middle - Self.minimumGap / 2
            end = middle + Self.minimumGap / 2
        }
        guard start >= minimumColumn, width - end >= minimumColumn else { return nil }
        leading = start
        gap = end - start
        trailing = width - end
    }
}

extension View {
    /// Caps a scrolling page at a comfortable reading width on regular-width
    /// screens such as iPhone Duo's inner display, centring it, and leaves
    /// compact widths as they are.
    func readableScrollWidth(_ maxWidth: CGFloat = ReadableWidth.page) -> some View {
        modifier(ReadableScrollWidth(maxWidth: maxWidth))
    }
}

enum ReadableWidth {
    static let page: CGFloat = 640
}

private struct ReadableScrollWidth: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        // Nil keeps the system's own margins wherever they are wider.
        let margin = (width - maxWidth) / 2
        content
            .contentMargins(.horizontal, sizeClass == .regular && margin > 20 ? margin : nil, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
