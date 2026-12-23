import AppKit
import DiarchyWindowsCore

/// Decoded pictures and icons, kept between openings so that the panel appears at once.
@MainActor
final class OverviewImages {
    private var pictures: [OverviewCard.ID: (jpeg: Data, image: CGImage)] = [:]
    private var applications: [pid_t: NSImage] = [:]
    private var icons: [Data: NSImage] = [:]

    func picture(of card: OverviewCard) -> CGImage? {
        switch card.picture {
        case nil: return nil
        case .image(let image): return image
        case .jpeg(let jpeg):
            if let cached = pictures[card.id], cached.jpeg == jpeg { return cached.image }
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                let image = CGImageSourceCreateImageAtIndex(
                    source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            else { return nil }
            pictures[card.id] = (jpeg, image)
            return image
        }
    }

    func icon(of card: OverviewCard) -> NSImage? {
        switch card.icon {
        case .missing: return nil
        case .application(let pid):
            if let cached = applications[pid] { return cached }
            let icon = NSRunningApplication(processIdentifier: pid)?.icon
            applications[pid] = icon
            return icon
        case .png(let png):
            if let cached = icons[png] { return cached }
            let icon = NSImage(data: png)
            icons[png] = icon
            return icon
        }
    }

    /// Forgets what belongs to windows that are gone.
    func keep(only cards: [OverviewCard]) {
        let ids = Set(cards.map(\.id))
        pictures = pictures.filter { ids.contains($0.key) }
        let processes = Set(cards.compactMap { if case .application(let pid) = $0.icon { pid } else { nil } })
        applications = applications.filter { processes.contains($0.key) }
    }
}
