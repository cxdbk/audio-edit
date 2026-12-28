import XCTest
@testable import AudioEdit

final class LibraryImportTests: XCTestCase {

    private var workDir: URL!
    private var libraryDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        libraryDir = workDir.appendingPathComponent("Audio Edit",
                                                    isDirectory: true)
        try FileManager.default.createDirectory(at: workDir,
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    private func makeSource(_ name: String, bytes: Int = 64) throws -> URL {
        let url = workDir.appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    func testCopyImportedFileCopiesIntoLibrary() throws {
        let source = try makeSource("song.mp3")
        let destination = try LibraryStore.copyImportedFile(from: source,
                                                            toFolder: libraryDir)
        XCTAssertEqual(destination.deletingLastPathComponent().path,
                       libraryDir.path)
        XCTAssertEqual(destination.lastPathComponent, "song.mp3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        // 源文件不动
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testCopyImportedFileCreatesMissingFolder() throws {
        let source = try makeSource("voice.m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryDir.path))
        let destination = try LibraryStore.copyImportedFile(from: source,
                                                            toFolder: libraryDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCopyImportedFileDeduplicatesName() throws {
        let source = try makeSource("a.wav")
        let first = try LibraryStore.copyImportedFile(from: source,
                                                      toFolder: libraryDir)
        let second = try LibraryStore.copyImportedFile(from: source,
                                                       toFolder: libraryDir)
        XCTAssertEqual(first.lastPathComponent, "a.wav")
        XCTAssertEqual(second.lastPathComponent, "a 2.wav")
    }

    func testCopyImportedFileRejectsUnsupportedExtension() throws {
        let source = try makeSource("notes.txt")
        XCTAssertThrowsError(
            try LibraryStore.copyImportedFile(from: source, toFolder: libraryDir))
    }

    func testStoreImportRefreshesItemsAndSurfacesError() throws {
        let store = LibraryStore(folder: libraryDir)
        XCTAssertTrue(store.items.isEmpty)

        let source = try makeSource("track.flac")
        let item = store.importFile(from: source)
        XCTAssertNotNil(item)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.name, "track.flac")
        XCTAssertNil(store.errorMessage)

        let bad = try makeSource("readme.txt")
        XCTAssertNil(store.importFile(from: bad))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.items.count, 1)
    }

    func testImportableContentTypesCoverCommonFormats() {
        let identifiers = Set(LibraryStore.importableContentTypes
            .map(\.identifier))
        XCTAssertTrue(identifiers.contains("public.audio"))
        XCTAssertTrue(identifiers.contains("public.mp3"))
        XCTAssertTrue(identifiers.contains("org.xiph.flac"))
    }
}
