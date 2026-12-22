import XCTest

final class HiDPIOverrideCommandTests: XCTestCase {
    func testPayloadRoundTripsWithoutAUserTemporaryFile() throws {
        let modes = [Data([0, 0, 15, 0, 0, 0, 8, 112]), Data(repeating: 0, count: 8)]
        let command = try HiDPIOverrideCommand.install(vendor: 0x610, product: 0xabcd, scaledModes: modes)
        let encoded = try XCTUnwrap(command.components(separatedBy: "/usr/bin/printf '%s' '").last?
            .components(separatedBy: "'").first)
        let payload = try XCTUnwrap(Data(base64Encoded: encoded))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: [Data]])
        XCTAssertEqual(plist, ["scale-resolutions": modes])
        XCTAssertTrue(command.contains("DisplayVendorID-610/DisplayProductID-abcd"))
        XCTAssertFalse(command.contains("crisp_hidpi_override.plist"))
        XCTAssertFalse(command.contains(NSTemporaryDirectory()))
        // The one copy is of the file already at the root-owned destination, never of a user-writable source.
        XCTAssertEqual(command.components(separatedBy: "/bin/cp").count, 2)
        XCTAssertTrue(command.contains("/bin/cp -P '\(HiDPIOverrideCommand.systemRoot)/DisplayVendorID-610/DisplayProductID-abcd'"))
    }

    func testRejectsEmptyOversizedAndMalformedModes() {
        for modes in [[Data](), [Data(repeating: 0, count: 7)], [Data(repeating: 0, count: 9)],
                      Array(repeating: Data(repeating: 0, count: 8), count: 4_097)] {
            XCTAssertThrowsError(try HiDPIOverrideCommand.install(vendor: 1, product: 2, scaledModes: modes))
        }
    }

    func testIdentifiersAreNumericAndCannotSupplyPaths() throws {
        let command = try HiDPIOverrideCommand.install(
            vendor: UInt32.max, product: 0, scaledModes: [Data(repeating: 0, count: 8)])
        XCTAssertTrue(command.contains("DisplayVendorID-ffffffff/DisplayProductID-0"))
    }

    func testAppleScriptLiteralPreservesShellQuotesAndBackslashes() {
        XCTAssertEqual(HiDPIOverrideCommand.appleScriptLiteral("echo \"$stage\" \\"), "echo \\\"$stage\\\" \\\\")
    }

    // MARK: - The scripts, run for real in a temporary folder (no administrator access)

    private let modes = [Data([0, 0, 20, 0, 0, 0, 11, 64]), Data([0, 0, 16, 0, 0, 0, 9, 0])]

    private func makeRoot() throws -> (root: String, file: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crisp-override-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("DisplayVendorID-610")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root.path, dir.appendingPathComponent("DisplayProductID-abcd"))
    }

    private func run(_ script: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func read(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    func testInstallAndRemoveKeepTheOtherKeysOfAFileThatWasThere() throws {
        let (root, file) = try makeRoot()
        // What another tool's override holds: a name, an EDID and a nested dictionary.
        let others: [String: Any] = ["DisplayProductName": "Mine", "IODisplayEDID": Data([0, 255, 255, 255, 0, 16, 172]),
                                     "nested": ["number": 3, "list": [1, 2]]]
        let theirs = others.merging(["scale-resolutions": [Data(repeating: 9, count: 8)]]) { $1 }
        try PropertyListSerialization.data(fromPropertyList: theirs, format: .binary, options: 0).write(to: file)

        XCTAssertEqual(try run(HiDPIOverrideCommand.install(vendor: 0x610, product: 0xabcd, scaledModes: modes,
                                                            root: root, owner: getuid())), 0)
        var now = try read(file)
        XCTAssertEqual(now["scale-resolutions"] as? [Data], modes)
        now["scale-resolutions"] = nil
        XCTAssertEqual(now as NSDictionary, others as NSDictionary)

        XCTAssertEqual(try run(HiDPIOverrideCommand.remove(vendor: 0x610, product: 0xabcd, root: root, owner: getuid())), 0)
        XCTAssertEqual(try read(file) as NSDictionary, others as NSDictionary)
        // No stage file is left beside it.
        let folder = file.deletingLastPathComponent().path
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["DisplayProductID-abcd"])
    }

    /// The script reads the file only from a folder that is the expected owner's alone. Here it expects
    /// root's and the folder is the test user's, so the file is replaced whole and then deleted, as before.
    func testAFileInAFolderThatIsNotTheOwnersIsNotReadFrom() throws {
        let (root, file) = try makeRoot()
        try PropertyListSerialization.data(fromPropertyList: ["DisplayProductName": "Mine"], format: .xml, options: 0)
            .write(to: file)
        XCTAssertEqual(try run(HiDPIOverrideCommand.install(vendor: 0x610, product: 0xabcd, scaledModes: modes, root: root)), 0)
        XCTAssertEqual(try read(file).keys.sorted(), ["scale-resolutions"])
        XCTAssertEqual(try run(HiDPIOverrideCommand.remove(vendor: 0x610, product: 0xabcd, root: root)), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFileWithOnlyTheKeyIsCreatedAndThenDeleted() throws {
        let (root, file) = try makeRoot()
        XCTAssertEqual(try run(HiDPIOverrideCommand.install(vendor: 0x610, product: 0xabcd, scaledModes: modes,
                                                            root: root, owner: getuid())), 0)
        XCTAssertEqual(try read(file)["scale-resolutions"] as? [Data], modes)
        XCTAssertEqual(try read(file).count, 1)
        XCTAssertEqual(try run(HiDPIOverrideCommand.remove(vendor: 0x610, product: 0xabcd, root: root, owner: getuid())), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testASymlinkAtTheDestinationIsReplacedAndItsTargetIsNeitherReadNorChanged() throws {
        let (root, file) = try makeRoot()
        let target = URL(fileURLWithPath: root).appendingPathComponent("elsewhere.plist")
        let secret = try PropertyListSerialization.data(fromPropertyList: ["Secret": "x"], format: .xml, options: 0)
        try secret.write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)

        XCTAssertEqual(try run(HiDPIOverrideCommand.install(vendor: 0x610, product: 0xabcd, scaledModes: modes,
                                                            root: root, owner: getuid())), 0)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: file.path))
        XCTAssertEqual(try read(file).keys.sorted(), ["scale-resolutions"])
        XCTAssertEqual(try Data(contentsOf: target), secret)
    }

    /// Parse only: this one is the script with the real system path.
    func testGeneratedShellSyntax() throws {
        let command = try HiDPIOverrideCommand.install(vendor: 1, product: 2, scaledModes: [Data(repeating: 0, count: 8)])
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n"]
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data(command.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
