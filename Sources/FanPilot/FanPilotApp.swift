import SwiftUI

@main
struct FanPilotApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            ContentView()
                .environmentObject(model)
        } label: {
            // Одна строка Text: в строке меню надёжно отображается иконка вместе с текстом.
            Text("\(Image(systemName: "wind")) \(model.menuTitle)").monospacedDigit()
        }
        .menuBarExtraStyle(.window)
    }
}
