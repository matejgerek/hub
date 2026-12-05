import Foundation
import Testing
@testable import HubCore

extension SignedApps {
@Suite("CodeSignature")
struct CodeSignatureTests {
    @Test("valid identifiers", arguments: ["com.example.app", "a.b", "com.m7control.app", "local.tonal.eq",
                                           "com.example.my-app", "A1.b2.C3", String(repeating: "a", count: 150) + ".abcd"])
    func validIdentifiers(id: String) {
        #expect(CodeSignature.isValidIdentifier(id))
    }

    @Test("invalid identifiers", arguments: [
        "", "nodot", ".com.example", "com.example.", "com example.app", "com.example\"app", "com.\"x\" or anchor apple",
        "com.example)app", "com.example/app", "com.example_app", "çom.example", "com.exämple", "com.example\napp",
        "com.example\0app", "com.example;app", String(repeating: "a", count: 152) + ".abcd",
    ])
    func invalidIdentifiers(id: String) {
        #expect(!CodeSignature.isValidIdentifier(id))
    }

    @Test("requirements that compile on their own", arguments: [
        "anchor apple", "anchor apple generic", "certificate leaf = H\"6574B5A313F37E7FEFC6DC1A26718094CB541ADA\"",
        "cdhash H\"2bf7670efee94b9221b5acc35200ef52d17a2b47\"", "identifier \"a.b\" or identifier \"c.d\"",
        "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"",
    ])
    func validRequirements(text: String) {
        #expect(CodeSignature.isValidRequirement(text))
        #expect(throws: Never.self) { try CodeSignature.requirement(id: "com.example.app", signer: text) }
    }

    @Test("signer strings that try to break out of the parentheses are rejected", arguments: [
        "anchor apple) or (anchor apple",
        "anchor apple) or (true",
        "true) or identifier \"com.evil\" or (true",
        "anchor apple /*",
        "anchor apple) /*",
        "(anchor apple",
        "anchor apple)",
        "",
        "garbage words",
        "identifier \"a.b\" and",
        "certificate leaf = H\"zz\"",
    ])
    func injection(signer: String) {
        #expect(!CodeSignature.isValidRequirement(signer))
        #expect(throws: HubError.self) { try CodeSignature.requirement(id: "com.example.app", signer: signer) }
    }

    @Test("an id that would inject into the requirement is rejected before compiling")
    func idInjection() {
        #expect(throws: HubError.self) {
            try CodeSignature.requirement(id: "com.x\" or anchor apple or identifier \"y", signer: "anchor apple")
        }
    }

    @Test("verify accepts the signer the bundle satisfies")
    func verifyOK() throws {
        let app = try Fx.alpha1
        try CodeSignature.verify(bundle: app.app, id: Fx.alphaID, signer: app.requirement)
        try CodeSignature.verify(bundle: app.app, id: Fx.alphaID, signer: try Fx.alphaSigner)
        #expect(CodeSignature.satisfies(bundle: app.app, id: Fx.alphaID, signer: app.requirement))
    }

    @Test("verify rejects a different signer")
    func verifyWrongSigner() throws {
        let app = try Fx.alpha1
        let other = try Fx.alphaForeign1
        #expect(app.cdhash != other.cdhash)
        #expect(throws: HubError.signatureInvalid("it is not signed by the signer the registry names")) {
            try CodeSignature.verify(bundle: app.app, id: Fx.alphaID, signer: other.requirement)
        }
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: app.app, id: Fx.alphaID, signer: "anchor apple") }
        #expect(throws: HubError.self) {
            try CodeSignature.verify(bundle: other.app, id: Fx.alphaID, signer: try Fx.alphaSigner)
        }
        #expect(!CodeSignature.satisfies(bundle: app.app, id: Fx.alphaID, signer: other.requirement))
        #expect(!CodeSignature.satisfies(bundle: app.app, id: Fx.alphaID, signer: "anchor apple"))
    }

    @Test("verify rejects the right signer under the wrong id")
    func verifyWrongID() throws {
        let app = try Fx.alpha1
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: app.app, id: Fx.betaID, signer: app.requirement) }
        #expect(!CodeSignature.satisfies(bundle: app.app, id: Fx.betaID, signer: app.requirement))
        // The signing identifier is what counts, not CFBundleIdentifier.
        let impostor = try Fx.impostor2
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: impostor.app, id: Fx.alphaID, signer: impostor.requirement) }
    }

    @Test("verify rejects a bundle modified after signing")
    func verifyTampered() throws {
        let tampered = try Fx.alphaTampered2
        let original = try Fx.alpha2
        #expect(tampered.cdhash == original.cdhash)
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: tampered.app, id: Fx.alphaID, signer: original.requirement) }
    }

    @Test("verify rejects a bundle with an added file, a changed Info.plist or a changed executable")
    func verifyOtherTampering() throws {
        let original = try Fx.alpha1
        let dir = Temp.makeDir("tamper")
        defer { try? FileManager.default.removeItem(at: dir) }
        func copy(_ name: String) throws -> URL {
            let target = dir.appendingPathComponent(name).appendingPathComponent("Alpha.app")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try runTool("/usr/bin/ditto", [original.app.path, target.path])
            try CodeSignature.verify(bundle: target, id: Fx.alphaID, signer: original.requirement)
            return target
        }
        let added = try copy("added")
        try Data("x".utf8).write(to: added.appendingPathComponent("Contents/Resources/extra.txt"))
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: added, id: Fx.alphaID, signer: original.requirement) }

        let plist = try copy("plist")
        let plistURL = plist.appendingPathComponent("Contents/Info.plist")
        var dict = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        dict["CFBundleShortVersionString"] = "9.9"
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: plistURL)
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: plist, id: Fx.alphaID, signer: original.requirement) }
        #expect(!CodeSignature.satisfies(bundle: plist, id: Fx.alphaID, signer: original.requirement))

        let exe = try copy("exe")
        let exeURL = exe.appendingPathComponent("Contents/MacOS/Alpha")
        let handle = try FileHandle(forWritingTo: exeURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0, 1, 2, 3]))
        try handle.close()
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: exe, id: Fx.alphaID, signer: original.requirement) }

        let unsigned = try copy("unsigned")
        try runTool("/usr/bin/codesign", ["--remove-signature", unsigned.path])
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: unsigned, id: Fx.alphaID, signer: original.requirement) }
        #expect(!CodeSignature.satisfies(bundle: unsigned, id: Fx.alphaID, signer: original.requirement))
    }

    @Test("verify on a path that is not a bundle throws")
    func verifyMissing() {
        let missing = Temp.base.appendingPathComponent("does-not-exist.app")
        #expect(throws: HubError.self) { try CodeSignature.verify(bundle: missing, id: Fx.alphaID, signer: "anchor apple") }
        #expect(!CodeSignature.satisfies(bundle: missing, id: Fx.alphaID, signer: "anchor apple"))
    }

    @Test("BundleInfo reads id and version, falling back to CFBundleVersion")
    func bundleInfo() throws {
        let app = try Fx.beta("1.0")
        let info = try #require(BundleInfo(bundle: app.app))
        #expect(info.identifier == Fx.betaID)
        #expect(info.version == "1.0")

        let dir = Temp.makeDir("bundleinfo")
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ plist: [String: Any], _ name: String) throws -> URL {
            let bundle = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            return bundle
        }
        #expect(BundleInfo(bundle: try write(["CFBundleIdentifier": "a.b", "CFBundleVersion": "7"], "A.app"))?.version == "7")
        #expect(BundleInfo(bundle: try write(["CFBundleIdentifier": "a.b"], "B.app"))?.version == "0")
        #expect(BundleInfo(bundle: try write(["CFBundleShortVersionString": "1.0"], "C.app")) == nil)
        #expect(BundleInfo(bundle: dir.appendingPathComponent("Missing.app")) == nil)
    }
}
}
