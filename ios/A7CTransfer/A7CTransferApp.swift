import SwiftUI

@main
struct A7CTransferApp: App {
    @StateObject private var model = TransferModel()
    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task(priority: .utility) {
                    await PhotoLUTCache.shared.preload(PhotoLUTCache.slogPreloadNames)
                }
        }
    }
}
