import AppKit
import Testing
@testable import Mysli

@MainActor
struct CGWindowListProviderTests {
    private func entry(id: CGWindowID, pid: Int32, layer: Int = 0) -> [CFString: Any] {
        [kCGWindowNumber: id, kCGWindowOwnerPID: pid, kCGWindowLayer: layer,
         kCGWindowBounds: ["X": CGFloat(10), "Y": CGFloat(20), "Width": CGFloat(300), "Height": CGFloat(200)]]
    }

    @Test func `Own ordinary windows are listed in front-to-back order, and own panels are not`() {
        let list = [entry(id: 1, pid: 7), entry(id: 2, pid: 7), entry(id: 3, pid: 99), entry(id: 4, pid: 99, layer: 25)]

        let windows = CGWindowListProvider.windows(in: list, ownPID: 7, ownOrdinaryWindowIDs: [2], primaryHeight: 900)

        #expect(windows.map(\.windowID) == [2, 3])
        #expect(windows.last?.frame == CGRect(x: 10, y: 680, width: 300, height: 200))
    }

    @Test func `Only titled windows that are not panels are ordinary`() {
        let titled = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let borderless = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)

        #expect(CGWindowListProvider.isOrdinary(titled))
        #expect(!CGWindowListProvider.isOrdinary(borderless))
        #expect(!CGWindowListProvider.isOrdinary(panel))
    }
}
