import SwiftUI

// iPhone Duo standing half folded on a table, like a small laptop: the picture takes the upper half,
// what you touch lies on the lower one. The fold comes from the system (reserved regions, iOS 27.1);
// everywhere else there is none and nothing changes.

extension GeometryProxy {
    /// The strip the fold takes, in this view's own coordinates, while the phone stands half folded
    /// with the fold from side to side. Nil when flat, closed or held like a book.
    var tabletopFold: CGRect? {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, macCatalyst 27.1, *) {
            return reservedRegions(kind: .division).first { $0.isActive && $0.frame.width > $0.frame.height }?.frame
        }
        #endif
        return nil
    }
}

extension View {
    /// Keeps `isOn` true while the phone stands half folded on a table.
    func onTabletop(_ isOn: Binding<Bool>) -> some View {
        onGeometryChange(for: Bool.self) { $0.tabletopFold != nil } action: { isOn.wrappedValue = $0 }
    }
}

/// Video on the upper half, everything else under the fold.
struct TabletopLayout<Top: View, Bottom: View>: View {
    @ViewBuilder let top: Top
    @ViewBuilder let bottom: Bottom

    var body: some View {
        GeometryReader { geo in
            let fold = geo.tabletopFold ?? CGRect(x: 0, y: geo.size.height / 2, width: geo.size.width, height: 0)
            VStack(spacing: 0) {
                top
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(height: max(0, fold.minY))
                    .background(Color.black)
                Color.clear.frame(height: fold.height)
                bottom.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        // The picture runs to the top edge; the lower half keeps the margins.
        .background(alignment: .top) { Color.black.frame(height: 200).ignoresSafeArea(edges: .top) }
    }
}
