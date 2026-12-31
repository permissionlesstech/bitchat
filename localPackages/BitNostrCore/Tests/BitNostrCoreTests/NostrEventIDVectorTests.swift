import BitNostrCore
import Testing

/// Fixed NIP-01 event IDs, computed with Python's `json` and `hashlib`.
/// The app signs and verifies with the same hasher, so a round trip cannot
/// find a hashing error. Do not take new IDs from `NostrEventCrypto`.
@Suite("Nostr event ID vectors")
struct NostrEventIDVectorTests {
    struct Vector: Sendable, CustomTestStringConvertible {
        let name: String
        var tags: [[String]] = []
        var content = ""
        let id: String

        var testDescription: String { name }
    }

    private static let vectors: [Vector] = [
        Vector(
            name: "slash stays as it is",
            content: "a/b",
            id: "2c24cbbc50bee57dade039fec567f4bd2b7ee1a730876f59484a9d3a9aed3f20"
        ),
        Vector(
            name: "quote",
            content: "say \"hi\"",
            id: "9ad2517bbb5f2121352e445c6c9965d0b402e1fb0d52d218ab6eb64144330ec4"
        ),
        Vector(
            name: "backslash",
            content: "C:\\temp",
            id: "ec554340032a028abdb7e05dee26d56ed177acf72cb3270be1e4e77ad83cf155"
        ),
        Vector(
            name: "newline",
            content: "one\ntwo",
            id: "cadc83d14ef597c6f3836b9eee813e65739684e012700e17594bec757430d10c"
        ),
        Vector(
            name: "carriage return",
            content: "one\rtwo",
            id: "ae2af0c770adba3ab8b7e2a8b76553209852200b894f5d3300cd396da113ab7d"
        ),
        Vector(
            name: "tab",
            content: "one\ttwo",
            id: "cc26829f879f7b356131bc814de56886b64355fd76c1736f6065207878bc886d"
        ),
        Vector(
            name: "backspace",
            content: "one\u{8}two",
            id: "af21991ae72a20dec1c1c7419813f528da90d94419e6009876e5db847dad5a83"
        ),
        Vector(
            name: "form feed",
            content: "one\u{C}two",
            id: "42c20fdf7e1d7c9d1f4dda35a9e222922c7a1eec7f79a6ada162a6e099dc04bd"
        ),
        // NIP-01 asks for these verbatim, but that is not valid JSON.
        // `JSON.stringify` and Python's `json` escape them as `\u00XX` too.
        Vector(
            name: "other control characters",
            content: "\u{0}\u{1}\u{1F}",
            id: "29dfa67d9802bdb5f0c141a09a35c01110d2d7b839e5d3f82ab895be9f813e89"
        ),
        Vector(
            name: "delete, line separator, accent and emoji stay as they are",
            content: "\u{7F}\u{2028}\u{E9}\u{1F44D}",
            id: "fa01db78af2f80a2ffac55b22a5a91bbbcad4d0154fa815b3a528b275900c1e6"
        ),
        Vector(
            name: "longer than the 512-byte buffer",
            content: String(repeating: String(repeating: "a", count: 200) + "\n", count: 3)
                + String(repeating: "b", count: 600)
                + String(repeating: "\n", count: 300),
            id: "be0e29d0c0b74925ef48cee6cd0a726f9c1bc2b8199f386b93995a9cc48e91ba"
        ),
        Vector(
            name: "tags, with an empty tag and an empty value",
            tags: [["t", "q\"\\\n"], [], ["e", "", "wss://relay.example/"]],
            id: "f94b7fcedf03397a2f6abe13dbc6c7db2abc23043c44bc5ad8076ce9fdff1e6c"
        )
    ]

    @Test("Event ID matches the fixed value", arguments: vectors)
    func eventIDMatchesFixedValue(_ vector: Vector) {
        let computed = NostrEventCrypto.computeEventID(
            pubkey: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
            createdAt: 1_700_000_000,
            kind: 1,
            tags: vector.tags,
            content: vector.content
        )
        #expect(computed.idHex == vector.id)
    }
}
