import Foundation

public enum ApplicationInfo {
    public static let name = "TokenTick"
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    public static let minimumMacOSVersion = "26.0"
}
