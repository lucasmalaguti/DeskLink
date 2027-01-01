import SwiftUI

@main
enum Main {
    static func main() {
        UpdateHelper.runIfAsked()
        DeskLinkApp.main()
    }
}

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

