import Foundation

public final class SentencePieceTokenizer: @unchecked Sendable {
    private struct VocabularyFile: Decodable {
        let pieces: [String]
        let unkId: Int?
        let bosId: Int?
        let eosId: Int?
        let padId: Int?

        enum CodingKeys: String, CodingKey {
            case pieces
            case unkId = "unk_id"
            case bosId = "bos_id"
            case eosId = "eos_id"
            case padId = "pad_id"
        }
    }

    private let pieces: [String]
    private let unkId: Int?
    private let bosId: Int?
    private let eosId: Int?
    private let padId: Int?

    public var count: Int {
        pieces.count
    }

    public convenience init(modelURL: URL?) throws {
        guard let modelURL else {
            throw GigaAMError
                .invalidArguments("SentencePieceTokenizer requires tokenizer.model URL")
        }

        let vocabURL = modelURL
            .deletingLastPathComponent()
            .appendingPathComponent("tokenizer_vocab.json")

        guard FileManager.default.fileExists(atPath: vocabURL.path) else {
            throw GigaAMError.fileNotFound(
                "\(vocabURL.path)."
            )
        }

        let data = try Data(contentsOf: vocabURL)
        try self.init(vocab: JSONDecoder().decode(VocabularyFile.self, from: data))
    }

    convenience init(v4ModelURL: URL) throws {
        var model =
            try SentencePieceProto(bytes: Array(Data(contentsOf: v4ModelURL))[...])
        var pieces: [String] = []
        var unknown: Int?
        while let field = try model.nextField() {
            guard field.number == 1, var entry = field.message else { continue }
            var piece: String?
            var type: UInt64 = 1
            while let attribute = try entry.nextField() {
                if attribute.number == 1, let bytes = attribute.message?.bytes {
                    piece = String(bytes: bytes, encoding: .utf8)
                }
                if attribute.number == 3, let value = attribute.value {
                    type = value
                }
            }
            guard let piece, type == 1 || type == 2 else {
                throw GigaAMError
                    .invalidManifest("Unsupported GigaAM v4 SentencePiece entry")
            }
            if type == 2 {
                unknown = pieces.count
            }
            pieces.append(piece)
        }
        guard pieces.count == 1024, let unknown else {
            throw GigaAMError
                .invalidManifest("Invalid GigaAM v4 SentencePiece vocabulary")
        }
        self.init(vocab: VocabularyFile(
            pieces: pieces,
            unkId: unknown,
            bosId: nil,
            eosId: nil,
            padId: nil
        ))
    }

    private init(vocab: VocabularyFile) {
        pieces = vocab.pieces
        unkId = vocab.unkId
        bosId = vocab.bosId
        eosId = vocab.eosId
        padId = vocab.padId
    }

    /// Raw sentencepiece piece for a token id. Nil for control tokens (bos/eos/pad)
    /// and out-of-range ids. `<unk>` is returned as-is.
    public func piece(forTokenId tokenId: Int) -> String? {
        guard tokenId >= 0, tokenId < pieces.count else { return nil }
        if tokenId == bosId || tokenId == eosId || tokenId == padId {
            return nil
        }
        return pieces[tokenId]
    }

    public func decode(tokenIds: [Int]) throws -> String {
        var text = ""

        for tokenId in tokenIds {
            guard tokenId >= 0, tokenId < pieces.count else {
                throw GigaAMError.invalidArguments(
                    "Token id out of vocabulary range: \(tokenId), vocab size: \(pieces.count)"
                )
            }

            if tokenId == bosId || tokenId == eosId || tokenId == padId {
                continue
            }

            let piece = pieces[tokenId]

            if tokenId == unkId || piece == "<unk>" {
                text += " ⁇ "
            } else {
                text += piece
            }
        }

        // SentencePiece uses U+2581 LOWER ONE EIGHTH BLOCK as whitespace marker.
        text = text.replacingOccurrences(of: "▁", with: " ")

        // SentencePiece decode removes the artificial leading whitespace.
        if text.hasPrefix(" ") {
            text.removeFirst()
        }

        return text
    }
}

/// Reads the protobuf fields used by the pinned model's SentencePiece vocabulary.
private struct SentencePieceProto {
    var bytes: ArraySlice<UInt8>

    mutating func nextField() throws
        -> (number: UInt64, value: UInt64?, message: Self?)?
    {
        guard !bytes.isEmpty else { return nil }
        let tag = try readVarint()
        let number = tag >> 3
        switch tag & 7 {
        case 0:
            return try (number, readVarint(), nil)
        case 1:
            _ = try readBytes(8)
        case 2:
            let size = try readVarint()
            guard let count = Int(exactly: size) else { throw Self.invalid }
            return try (number, nil, Self(bytes: readBytes(count)))
        case 5:
            _ = try readBytes(4)
        default:
            throw Self.invalid
        }
        return (number, nil, nil)
    }

    private mutating func readVarint() throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 7) {
            guard let byte = bytes.popFirst(),
                  shift < 63 || byte <= 1 else { throw Self.invalid }
            value |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 {
                return value
            }
        }
        throw Self.invalid
    }

    private mutating func readBytes(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count <= bytes.count else { throw Self.invalid }
        let field = bytes.prefix(count)
        bytes = bytes.dropFirst(count)
        return field
    }

    private static let invalid = GigaAMError
        .invalidManifest("Malformed SentencePiece model")
}
