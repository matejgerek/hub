import Testing
@testable import HubCore

@Suite("Version")
struct VersionTests {
    @Test("parses dotted numeric versions", arguments: [
        ("1", [1]), ("1.0", [1, 0]), ("1.0.42", [1, 0, 42]), ("26.0.1", [26, 0, 1]),
        ("0.0.0", [0, 0, 0]), ("01.002", [1, 2]), ("1.2.3.4.5.6", [1, 2, 3, 4, 5, 6]),
        ("999999999.1", [999_999_999, 1]), (" 1.2 ", [1, 2]),
    ])
    func parsesValid(text: String, parts: [Int]) throws {
        let version = try #require(Version(text))
        #expect(version.parts == parts)
    }

    @Test("rejects malformed versions", arguments: [
        "", " ", ".", "1.", ".1", "1..2", "a", "1.a", "1.0b", "v1.0", "-1", "1.-2", "+1", "1,0", "1 .0",
        "1.2.3.4.5.6.7", "1234567890", "1.1234567890", "1.0\n", "١.٢", "１.０", "1e3", "0x10",
    ])
    func rejectsInvalid(text: String) {
        #expect(Version(text) == nil)
    }

    @Test("compares numerically, not as text")
    func numericComparison() throws {
        let v = { (s: String) throws -> Version in try #require(Version(s)) }
        #expect(try v("1.0.10") > v("1.0.9"))
        #expect(try v("1.10") > v("1.9"))
        #expect(try v("2") > v("1.99.99"))
        #expect(try v("1.0") < v("1.0.1"))
        #expect(try v("1.0.0.1") > v("1"))
        #expect(try !(v("1.0") < v("1.0.0")))
        #expect(try !(v("1.0.0") < v("1.0")))
        #expect(try v("1.0") <= v("1.0.0"))
        #expect(try v("1.0.42") >= v("1.0.42"))
    }

    @Test("missing parts count as zero for equality and hashing")
    func equalityAndHash() throws {
        let a = try #require(Version("1.0"))
        let b = try #require(Version("1.0.0"))
        let c = try #require(Version("1"))
        #expect(a == b)
        #expect(b == c)
        #expect(a.hashValue == b.hashValue)
        #expect(b.hashValue == c.hashValue)
        #expect(Set([a, b, c]).count == 1)
        #expect(try #require(Version("1.0.1")) != a)
        #expect(try #require(Version("0")) == #require(Version("0.0.0")))
        // The text is kept as written.
        #expect(a.description == "1.0")
        #expect(b.description == "1.0.0")
    }

    @Test("ordering is a strict weak order over a mixed list")
    func sorting() throws {
        let texts = ["1.0.10", "1.0.9", "1.0", "0.9", "1.0.1", "10.0", "2.0", "1.0.0"]
        let sorted = try texts.map { try #require(Version($0)) }.sorted().map(\.description)
        #expect(sorted.first == "0.9")
        #expect(sorted.last == "10.0")
        #expect(Array(sorted[1...2]).sorted() == ["1.0", "1.0.0"])
        #expect(Array(sorted[3...]) == ["1.0.1", "1.0.9", "1.0.10", "2.0", "10.0"])
    }
}
