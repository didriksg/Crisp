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

/// A private Core Animation filter by name; nil when this macOS lacks the class or the filter, and every
/// fallback depends on that nil. The selector is checked first (performing a missing one crashes), then
/// the name against the system's list (filterWithName: returns an inert object for any name).
enum PrivateFilter {
    static func make(_ name: String) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterWithName:")),
              types.contains(name)
        else { return nil }
        return filterClass.perform(NSSelectorFromString("filterWithName:"), with: name)?
            .takeUnretainedValue() as? NSObject
    }

    private static let types: Set<String> = {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterTypes")),
              let names = filterClass.perform(NSSelectorFromString("filterTypes"))?
                .takeUnretainedValue() as? [String]
        else { return [] }
        return Set(names)
    }()
}
