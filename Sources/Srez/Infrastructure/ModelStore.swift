import CryptoKit
import Foundation
import GigaAM

actor ModelStore {
    private let prepareModel: @Sendable (@escaping @Sendable (MeetingEvent) async
        -> Void) async throws -> GigaAMConfiguration
    private var recognizer: GigaAMRecognizer?

    init(prepare: @escaping @Sendable (@escaping @Sendable (MeetingEvent) async
            -> Void) async throws -> GigaAMConfiguration = {
        try await ModelStore.prepare(update: $0)
    }) {
        prepareModel = prepare
    }

    /// One transcription worker owns this store; unload only after its queue drains.
    func load(update: @escaping @Sendable (MeetingEvent) async -> Void) async throws
        -> GigaAMRecognizer
    {
        try Task.checkCancellation()
        if let recognizer {
            return recognizer
        }
        let configuration = try await prepareModel(update)
        try Task.checkCancellation()
        await update(.stage(.loadingModel))
        let loaded = try GigaAMRecognizer(configuration: configuration)
        try Task.checkCancellation()
        recognizer = loaded
        return loaded
    }

    func unload() {
        recognizer = nil
    }

    /// Pin the bundle and checksums together so upstream changes cannot mix model
    /// versions.
    private static let source: URL = {
        let model = ModelBundle.v4Manifest
        return URL(
            string: "https://huggingface.co/\(model.sourceModel)/resolve/\(model.sourceRevision)/"
        )!
    }()

    private static let files = [
        (
            "model.safetensors",
            "2c38690c38edbd9dfc2190f1a2dacdcfbea2a692078457fc145a6034c031840a"
        ),
        (
            "e2e_tokenizer.model",
            "f547bcb38e071694ef1ddb25d9d40c86b4ab88cd0b16ab9fd52f27dd52c48e39"
        ),
    ]

    static func prepare(update: @escaping @Sendable (MeetingEvent) async
        -> Void) async throws -> GigaAMConfiguration
    {
        let fm = FileManager.default
        let directory = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("Srez/Models/GigaAM-v4-MLX", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        await update(.stage(.checkingModel))
        for (index, file) in files.enumerated() {
            try await installFile(named: file.0, checksum: file.1, in: directory) { url in
                await update(
                    .stage(.downloadingModel(file: index + 1, total: files.count))
                )
                return try await URLSession.shared.download(from: url)
            }
        }
        return GigaAMConfiguration(variant: .v4, modelDirectory: directory)
    }

    static func installFile(
        named name: String, checksum: String, in directory: URL,
        download: (URL) async throws -> (URL, URLResponse)
    ) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let destination = directory.appendingPathComponent(name)
        if try matchesChecksum(destination, checksum: checksum) {
            return
        }
        do {
            let (
                temporary,
                response
            ) = try await download(source.appendingPathComponent(name))
            defer { try? fm.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  response.statusCode == 200
            else {
                throw MeetingError(
                    message: "Не удалось скачать модель. Проверьте подключение к интернету и повторите попытку."
                )
            }
            guard try matchesChecksum(temporary, checksum: checksum) else {
                throw MeetingError(
                    message: "Файл модели повреждён. Повторите скачивание."
                )
            }
            try Task.checkCancellation()
            if fm
                .fileExists(atPath: destination.path)
            {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: temporary, to: destination)
        } catch {
            // URLSession reports cancellation as URLError; the queue expects
            // CancellationError.
            try Task.checkCancellation()
            throw error
        }
    }

    private static func matchesChecksum(_ url: URL, checksum: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 1_048_576),
                  !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == checksum
    }
}
