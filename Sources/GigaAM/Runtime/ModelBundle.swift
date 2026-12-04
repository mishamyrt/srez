import Foundation

public struct ModelBundle: Sendable {
    public let directory: URL?
    public let manifest: GigaAMManifest
    public let weightsURL: URL?
    public let tokenizerURL: URL?

    public static let v4Manifest = GigaAMManifest(
        name: "GigaAM v4 E2E RNN-T",
        bundleId: "gigaam-v4-rnnt",
        sourceModel: "ai-sage/GigaAM-v4",
        sourceRevision: "9fe3ebf50c9e0cce5eed60d546938632238b6a96",
        architecture: "Zapformer RNN-T",
        precision: "F16 encoder / F32 head weights",
        runtime: "MLX",
        sampleRate: 16000,
        channels: 1,
        weightsFile: "model.safetensors",
        tokenizerFile: "e2e_tokenizer.model",
        targetPlatforms: ["macOS"]
    )

    public static func load(configuration: GigaAMConfiguration) throws -> Self {
        if let directory = configuration.modelDirectory {
            let manifest = configuration.variant == .v4 ? v4Manifest : nil
            return try loadExternal(directory: directory, manifest: manifest)
        }

        return try loadBundled()
    }

    private static func loadExternal(
        directory: URL,
        manifest: GigaAMManifest?
    ) throws -> Self {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
              isDir.boolValue
        else {
            throw GigaAMError.modelDirectoryNotFound(directory.path)
        }

        let manifest = try manifest ?? loadManifest(in: directory)
        let weightsURL = directory.appendingPathComponent(manifest.weightsFile)
        let tokenizerURL = manifest.tokenizerFile
            .map { directory.appendingPathComponent($0) }

        return Self(
            directory: directory,
            manifest: manifest,
            weightsURL: FileManager.default
                .fileExists(atPath: weightsURL.path) ? weightsURL : nil,
            tokenizerURL: tokenizerURL
                .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        )
    }

    private static func loadManifest(in directory: URL) throws -> GigaAMManifest {
        let url = directory.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw GigaAMError.manifestNotFound(url.path)
        }
        return try JSONDecoder().decode(GigaAMManifest.self, from: Data(contentsOf: url))
    }

    private static func loadBundled() throws -> Self {
        throw GigaAMError.manifestNotFound(
            "No bundled model found. Use GigaAMConfiguration(modelDirectory:) " +
                "to provide the model path explicitly."
        )
    }
}
