import DiskArbitration
import Foundation

/// Where a running copy of ToneDown really is, for "Remove ToneDown…".
///
/// Two cases need care:
/// - App Translocation. macOS runs a quarantined app that wasn't moved by
///   Finder (opened straight from Downloads, say) from a random read-only
///   path. The copy to move to the Bin is the original.
/// - The disk image. Opened from the mounted DMG, ToneDown can't move itself
///   anywhere; the person should eject the disk image instead.
public enum AppLocation: Equatable, Sendable {
    /// A copy that can go to the Bin.
    case folder(URL)
    /// On a mounted disk image. `volume` is where it is mounted.
    case diskImage(URL, volume: URL)
    /// On some other disk that can't be changed.
    case readOnly(URL)

    public var url: URL {
        switch self {
        case .folder(let url), .diskImage(let url, _), .readOnly(let url): url
        }
    }

    /// Where the app at `bundle` (normally `Bundle.main.bundleURL`) really is.
    public static func of(_ bundle: URL) -> AppLocation {
        let url = original(of: bundle)
        // statfs rather than URL resource values: those call the sealed
        // system volume writable.
        var info = statfs()
        guard statfs(url.path, &info) == 0, info.f_flags & UInt32(MNT_RDONLY) != 0 else { return .folder(url) }
        let mountPoint = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let volume = URL(fileURLWithPath: mountPoint, isDirectory: true)
        return isDiskImage(volume) ? .diskImage(url, volume: volume) : .readOnly(url)
    }

    /// The original path of a translocated app, or `url` itself.
    public static func original(of url: URL) -> URL {
        guard let functions = Translocation.functions else { return url }
        var translocated = false
        guard functions.isTranslocated(url as CFURL, &translocated, nil), translocated,
              let original = functions.originalPath(url as CFURL, nil)?.takeRetainedValue() else { return url }
        return original as URL
    }

    /// Whether `volume` is a mounted disk image.
    public static func isDiskImage(_ volume: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return false }
        return description[kDADiskDescriptionDeviceModelKey] as? String == "Disk Image"
    }
}

/// SecTranslocate lives in Security.framework without a public header.
/// It's what Sparkle and others use to find a translocated app's original.
private enum Translocation {
    typealias IsTranslocated = @convention(c) (CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool
    typealias OriginalPath = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?

    struct Functions: @unchecked Sendable {
        let isTranslocated: IsTranslocated
        let originalPath: OriginalPath
    }

    static let functions: Functions? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let isTranslocated = dlsym(handle, "SecTranslocateIsTranslocatedURL"),
              let originalPath = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        return Functions(isTranslocated: unsafeBitCast(isTranslocated, to: IsTranslocated.self),
                         originalPath: unsafeBitCast(originalPath, to: OriginalPath.self))
    }()
}
