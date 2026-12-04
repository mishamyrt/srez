import Foundation
import XCTest
@testable import GigaAM

final class GigaAMV4Tests: XCTestCase {
    func testSentencePieceVocabularyPreservesBilingualPieces() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }

        func entry(_ piece: String, type: UInt8 = 1) -> [UInt8] {
            let bytes = Array(piece.utf8)
            return [0x0A, UInt8(bytes.count + 4), 0x0A, UInt8(bytes.count)] + bytes + [
                0x18,
                type,
            ]
        }
        let pieces = entry("<unk>", type: 2) + entry("▁Hello") + entry("▁мир") +
            entry("!")
        let vocabulary = Data(pieces + Array(repeating: entry("x"), count: 1020)
            .flatMap { $0 })
        try vocabulary.write(to: url)

        let tokenizer = try SentencePieceTokenizer(v4ModelURL: url)
        XCTAssertEqual(tokenizer.count, 1024)
        XCTAssertEqual(try tokenizer.decode(tokenIds: [1, 2, 3]), "Hello мир!")

        // A truncated protobuf must fail even if all vocabulary entries are present.
        try (vocabulary + Data([0x12, 0x80])).write(to: url)
        XCTAssertThrowsError(try SentencePieceTokenizer(v4ModelURL: url))
    }

    /// Set TEST_RUNNER_SREZ_GIGAAM_V4_TEST_DIR for xcodebuild with the official
    /// model.safetensors, e2e_tokenizer.model and zvasil's public fleurs-ru.wav.
    func testOfficialWeightsTranscribeRussianSpeech() async throws {
        guard let path = ProcessInfo.processInfo.environment["SREZ_GIGAAM_V4_TEST_DIR"]
        else {
            throw XCTSkip(
                "Set SREZ_GIGAAM_V4_TEST_DIR to run the test with official weights."
            )
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let recognizer = try GigaAMRecognizer(configuration: .init(
            variant: .v4,
            modelDirectory: directory
        ))
        let result = try await recognizer
            .transcribe(url: directory.appendingPathComponent("fleurs-ru.wav"))
        XCTAssertEqual(
            result.text,
            "Основной религией в Молдавии является православное христианство."
        )
        XCTAssertEqual(result.words.count, 7)
        let duration = try XCTUnwrap(result.duration)
        XCTAssertTrue(result.words
            .allSatisfy { $0.start < $0.end && $0.end <= duration })
    }
}
