import SwiftUI

@main
struct DeskLinkApp: App {
    @NSApplicationDelegateAdaptor(DeskLinkAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            DeskLinkMenu(model: appDelegate.model)
        } label: {
            Image(nsImage: DeskLinkMenuIcon.image)
        }
    }
}

