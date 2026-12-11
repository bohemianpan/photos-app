import Core
import PhotosAppUI
import SwiftUI

@main
struct PhotosApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            if ZoomBench.isEnabled {
                ZoomBench().ignoresSafeArea()
            } else {
                RootView(model: appDelegate.model)
            }
        }
    }
}
