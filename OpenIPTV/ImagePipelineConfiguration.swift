import Foundation
import Nuke

enum ImagePipelineConfiguration {
    /// Call once at app launch. Replaces Nuke's shared pipeline with one
    /// tuned for IPTV poster loads:
    /// - 100 MB in-memory LRU (recently viewed posters stay warm)
    /// - 250 MB on-disk LRU (survives relaunches, auto-evicts oldest)
    /// - Nuke's stock `DataLoader` with a 20 s request timeout. Artwork loads
    ///   exactly as the panel lists it, http or https; many image hosts are
    ///   HTTP-only, and ATS allows cleartext (`NSAllowsArbitraryLoads`).
    /// - Rate-limiter on (avoid thundering-herd when a grid of 50 tiles appears)
    static func apply() {
        let dataCache = try? DataCache(name: "com.openiptv.images")
        dataCache?.sizeLimit = 250 * 1024 * 1024

        let imageCache = ImageCache()
        imageCache.costLimit = 100 * 1024 * 1024
        imageCache.countLimit = 600

        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 20

        let pipeline = ImagePipeline {
            $0.dataCache = dataCache
            $0.imageCache = imageCache
            $0.dataLoader = DataLoader(configuration: sessionConfiguration)
            $0.isRateLimiterEnabled = true
            $0.isTaskCoalescingEnabled = true
        }

        ImagePipeline.shared = pipeline
    }
}
