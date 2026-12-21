import Foundation

/// A function from a framework Crisp never links (private API), looked up at runtime; nil when the
/// framework or the symbol is missing on this macOS.
func privateSymbol<T>(_ framework: String, _ name: String, as _: T.Type) -> T? {
    guard let handle = dlopen(framework, RTLD_LAZY), let symbol = dlsym(handle, name) else { return nil }
    return unsafeBitCast(symbol, to: T.self)
}

enum PrivateFramework {
    static let displayServices = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    static let coreDisplay = "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"
    static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
}
