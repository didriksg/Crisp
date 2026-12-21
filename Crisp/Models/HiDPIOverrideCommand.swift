import Foundation

/// Builds the one-shot authorized install without a user-writable source path. Only numeric
/// display identifiers and Base64-encoded, validated plist bytes enter the shell.
enum HiDPIOverrideCommand {
    static let systemRoot = "/Library/Displays/Contents/Resources/Overrides"

    /// `root` and `owner` are for the tests, which run the script in a temporary folder of their own.
    static func install(vendor: UInt32, product: UInt32, scaledModes: [Data],
                        root: String = systemRoot, owner: uid_t = 0) throws -> String {
        guard !scaledModes.isEmpty, scaledModes.count <= 4_096,
              scaledModes.allSatisfy({ $0.count == 8 }) else { throw InvalidModes() }
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["scale-resolutions": scaledModes], format: .xml, options: 0)
        // Headroom for Base64 and the shell template below macOS's argument limit.
        guard data.count <= 96 * 1_024 else { throw InvalidModes() }
        let (directory, destination) = paths(vendor: vendor, product: product, root: root)
        return """
        set -eu
        /bin/mkdir -p '\(directory)'
        stage=$(/usr/bin/mktemp '\(directory)/.crisp-override.XXXXXXXX')
        trap '/bin/rm -f "$stage" "$stage.merge"' EXIT
        /usr/bin/printf '%s' '\(data.base64EncodedString())' | /usr/bin/base64 -D > "$stage"
        /usr/bin/plutil -lint -s "$stage"
        \(copyExisting(destination, in: directory, owner: owner))
        # A file that was already there keeps its other keys: only scale-resolutions is replaced. One that
        # cannot be merged (not a plist, not a dictionary) is replaced whole, as macOS could not use it either.
        if [ -f "$stage.merge" ] && [ ! -L "$stage.merge" ] && /usr/bin/plutil -lint -s "$stage.merge"; then
            /usr/libexec/PlistBuddy -c 'Delete :scale-resolutions' "$stage.merge" >/dev/null 2>&1 || true
            if /usr/libexec/PlistBuddy -c "Merge $stage" "$stage.merge" >/dev/null 2>&1; then
                /usr/bin/plutil -lint -s "$stage.merge"
                /bin/mv -f "$stage.merge" "$stage"
            fi
        fi
        /bin/chmod 644 "$stage"
        # rename(2) replaces a symlink at the destination, it does not follow it.
        /bin/mv -f "$stage" '\(destination)'
        """
    }

    /// Takes scale-resolutions out again. A file with other keys keeps them; a file with nothing else goes.
    static func remove(vendor: UInt32, product: UInt32, root: String = systemRoot, owner: uid_t = 0) -> String {
        let (directory, destination) = paths(vendor: vendor, product: product, root: root)
        return """
        set -eu
        [ -d '\(directory)' ] || exit 0
        stage=$(/usr/bin/mktemp '\(directory)/.crisp-override.XXXXXXXX')
        trap '/bin/rm -f "$stage" "$stage.merge"' EXIT
        \(copyExisting(destination, in: directory, owner: owner))
        if [ -f "$stage.merge" ] && [ ! -L "$stage.merge" ] && /usr/bin/plutil -lint -s "$stage.merge"; then
            /usr/libexec/PlistBuddy -c 'Delete :scale-resolutions' "$stage.merge" >/dev/null 2>&1 || true
            if [ "$(/usr/bin/plutil -p "$stage.merge" | /usr/bin/tr -d '[:space:]')" != '{}' ]; then
                /bin/chmod 644 "$stage.merge"
                /bin/mv -f "$stage.merge" '\(destination)'
                exit 0
            fi
        fi
        /bin/rm -f '\(destination)'
        """
    }

    private static func paths(vendor: UInt32, product: UInt32, root: String) -> (directory: String, destination: String) {
        let directory = "\(root)/DisplayVendorID-\(String(vendor, radix: 16))"
        return (directory, "\(directory)/DisplayProductID-\(String(product, radix: 16))")
    }

    /// The one file the script reads as root is the destination, and only from a folder that is the owner's
    /// alone (root's, not writable by group or others), so no other user can have put it there. Otherwise
    /// the file is replaced whole, as before. -P: a symlink is copied as a link and then refused, never read
    /// through.
    private static func copyExisting(_ destination: String, in directory: String, owner: uid_t) -> String {
        """
        if [ -f '\(destination)' ] && [ ! -L '\(destination)' ] \\
            && [ -n "$(/usr/bin/find '\(directory)' -maxdepth 0 -user \(owner) ! -perm +022)" ]; then
            /bin/cp -P '\(destination)' "$stage.merge"
        fi
        """
    }

    /// The authorization helper expects an already escaped AppleScript literal.
    static func appleScriptLiteral(_ command: String) -> String {
        command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private struct InvalidModes: LocalizedError {
        var errorDescription: String? { "Invalid HiDPI scale resolutions" }
    }
}
