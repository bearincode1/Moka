import AppKit

/// The Folio II coffee illustration (a moka pot on a warm disc), one cut per appearance.
public enum FolioArt {
    /// The moka pot illustration for light or dark surfaces; 400 × 170 pt.
    public static func mokaPot(dark: Bool) -> NSImage? {
        let name = dark ? "moka-dark@2x" : "moka-light@2x"
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources/Folio"),
              let rep = NSImageRep(contentsOf: url) else { return nil }
        let image = NSImage(size: NSSize(width: CGFloat(rep.pixelsWide) / 2, height: CGFloat(rep.pixelsHigh) / 2))
        rep.size = image.size
        image.addRepresentation(rep)
        return image
    }
}
