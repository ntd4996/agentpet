import XCTest
@testable import AgentPetCore

final class PetPackPathsTests: XCTestCase {
    private var root: URL!
    private var pack: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        pack = root.appendingPathComponent("pets/boba")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSafeSlugs() {
        for slug in ["boba", "my-pet_2", "猫", "a.b"] {
            XCTAssertTrue(PetPackPaths.isSafeSlug(slug), slug)
        }
        for slug in ["", ".", "..", "../x", "a/b", "a\\b", ".hidden", "C:x", "a\0b", "a\nb", String(repeating: "a", count: 129)] {
            XCTAssertFalse(PetPackPaths.isSafeSlug(slug), slug)
        }
    }

    func testPlainFileResolvesInsidePack() throws {
        let url = try XCTUnwrap(PetPackPaths.resolveFile("spritesheet.webp", in: pack))
        XCTAssertEqual(url.lastPathComponent, "spritesheet.webp")
        XCTAssertTrue(url.path.hasPrefix(pack.resolvingSymlinksInPath().path + "/"))
        XCTAssertNotNil(PetPackPaths.resolveFile("pet.json", in: pack))
    }

    func testTraversalAndAbsolutePathsAreRejected() {
        for path in ["../x.png", "../../.zshrc", "a/../../x", "./x", "a//b", "/etc/passwd", "~/x", "a\\..\\x", "C:x", "x\0.png", "", "a/", "x\n.png"] {
            XCTAssertNil(PetPackPaths.resolveFile(path, in: pack), path)
        }
    }

    func testSiblingPrefixIsRejected() throws {
        let sibling = root.appendingPathComponent("pets/boba-evil")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let link = pack.appendingPathComponent("out")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)
        XCTAssertNil(PetPackPaths.resolveFile("out/x.png", in: pack))
    }

    func testSymlinkedFileInsidePackIsRejected() throws {
        let outside = root.appendingPathComponent("victim.txt")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: pack.appendingPathComponent("sheet.png"), withDestinationURL: outside)
        XCTAssertNil(PetPackPaths.resolveFile("sheet.png", in: pack))
    }

    func testExistingRegularFileIsAllowedForOverwrite() throws {
        try Data("old".utf8).write(to: pack.appendingPathComponent("spritesheet.png"))
        XCTAssertNotNil(PetPackPaths.resolveFile("spritesheet.png", in: pack))
    }
}
