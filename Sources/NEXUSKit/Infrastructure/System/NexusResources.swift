import Foundation

enum NexusResources {
    static let bundle: Bundle = {
        // В .app пакет лежит в Contents/Resources. При запуске через SwiftPM
        // путь к пакету определяет сгенерированный аксессор Bundle.module.
        if let url = Bundle.main.url(forResource: "NEXUS_NEXUSKit", withExtension: "bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()
}
