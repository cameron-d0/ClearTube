#if os(macOS)
import SwiftUI

// Only for compile-checking the screens with macOS SwiftUI (the Mac's command-line
// tools have no tvOS SDK). Never part of the Apple TV build.

extension PrimitiveButtonStyle where Self == BorderlessButtonStyle {
    static var card: BorderlessButtonStyle { .borderless }
}

extension View {
    func fullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, content: content)
    }

    func fullScreenCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, content: content)
    }
}
#endif
