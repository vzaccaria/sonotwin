import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct WAVWriterTests {
    @Test
    func refusesToOverwriteAnExistingFile() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("previous recording".utf8).write(to: url)

        #expect(throws: WAVWriter.WriterError.self) {
            _ = try WAVWriter(outputPath: url)
        }
        #expect(try Data(contentsOf: url) == Data("previous recording".utf8))
    }

    @Test
    func headerTracksDataWithoutFinalize() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url, headerUpdateBytes: 1_000)

        writer.appendSamples(Data(count: 600))
        #expect(dataSizeField(url) == 0)
        writer.appendSamples(Data(count: 600))

        // As after a crash: the file was never finalized, yet its header covers the data.
        #expect(dataSizeField(url) == 1_200)
        #expect(riffSizeField(url) == 1_236)
        #expect(try Data(contentsOf: url).count == 44 + 1_200)
    }

    @Test
    func stopsCleanlyAtTheSizeLimit() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(outputPath: url, maxDataBytes: 1_000)

        writer.appendSamples(Data(count: 800))
        #expect(writer.failure == nil)
        writer.appendSamples(Data(count: 400))
        #expect(writer.failure != nil)
        writer.appendSamples(Data(count: 100))
        try writer.finalize()

        #expect(dataSizeField(url) == 800)
        #expect(try Data(contentsOf: url).count == 44 + 800)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WAVWriterTests-\(UUID().uuidString).wav")
    }

    private func dataSizeField(_ url: URL) -> UInt32? {
        field(url, at: 40)
    }

    private func riffSizeField(_ url: URL) -> UInt32? {
        field(url, at: 4)
    }

    private func field(_ url: URL, at offset: Int) -> UInt32? {
        guard let data = try? Data(contentsOf: url), data.count >= offset + 4 else { return nil }
        return data[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }
}
