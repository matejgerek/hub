import Foundation
import Testing
@testable import HubCore

@Suite("Status reports")
struct StatusReportTests {
    private let store = StatusReportStore(directory: Temp.makeDir("status"))

    private func write(_ json: String, id: String = Fx.alphaID) throws {
        try Data(json.utf8).write(to: store.directory.appendingPathComponent("\(id).json"))
    }

    @Test("a report written by the store reads back")
    func roundTrip() throws {
        let report = StatusReport(id: Fx.alphaID, reported: Date(timeIntervalSince1970: 1_800_000_000),
                                  permissions: ["accessibility": .granted, "microphone": .denied,
                                                "camera": .undetermined, "local-network": .unknown])
        try store.write(report)
        #expect(store.load(Fx.alphaID) == report)
        store.remove(Fx.alphaID)
        #expect(store.load(Fx.alphaID) == nil)
    }

    @Test("the documented example is a valid report")
    func example() throws {
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../schema/examples/status.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(StatusReport.self, from: Data(contentsOf: example))
        #expect(report.id == "com.m7control.app")
        #expect(report.permissions == ["accessibility": .granted])
        #expect(report.reported != nil)
    }

    @Test("unknown states and fields are ignored, a missing date is fine")
    func tolerant() throws {
        try write(#"{"schema":"hub-status/1.1","id":"com.hubtest.alpha","health":"ok","#
                  + #""permissions":{"microphone":"granted","camera":"limited"}}"#)
        let report = try #require(store.load(Fx.alphaID))
        #expect(report.permissions == ["microphone": .granted])
        #expect(report.reported == nil)
    }

    @Test("a file that is not a valid report about this app is ignored", arguments: [
        "not json",
        #"{"schema":"hub-status/2","id":"com.hubtest.alpha","permissions":{}}"#,
        #"{"schema":"hub-status/1","id":"com.hubtest.beta","permissions":{"microphone":"granted"}}"#,
        #"{"schema":"hub-status/1","id":"com.hubtest.alpha","permissions":["microphone"]}"#,
        #"{"schema":"hub-status/1","id":"com.hubtest.alpha","permissions":{},"pad":""#
            + String(repeating: "x", count: StatusReportStore.maxSize) + #""}"#,
    ])
    func rejects(_ json: String) throws {
        try write(json)
        #expect(store.load(Fx.alphaID) == nil)
    }

    @Test("a link is not followed")
    func ignoresLinks() throws {
        try store.write(StatusReport(id: Fx.betaID, permissions: ["microphone": .granted]))
        try FileManager.default.createSymbolicLink(
            at: store.directory.appendingPathComponent("\(Fx.alphaID).json"),
            withDestinationURL: store.directory.appendingPathComponent("\(Fx.betaID).json"))
        #expect(store.load(Fx.alphaID) == nil)
    }

    @Test("an id that is not reverse-DNS never becomes a path", arguments: ["../state", "a/b.c", "", ".hidden.x"])
    func invalidIDs(_ id: String) {
        #expect(store.load(id) == nil)
        #expect(throws: HubError.self) { try store.write(StatusReport(id: id, permissions: [:])) }
    }
}

extension SignedApps {
@Suite("Engine: permission status")
struct EnginePermissionStatusTests {
    @Test("an installed app's report shows up for the permissions its manifest declares")
    func showsDeclaredPermissions() async throws {
        try await withHub { hub in
            let reported = Date(timeIntervalSince1970: 1_800_000_000)
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, reported: reported,
                                                   permissions: ["microphone": .denied, "camera": .granted]))
            let engine = try await engineWithAlpha1(hub)
            let entry = try #require(await engine.entry(Fx.alphaID))
            #expect(entry.permissionStates == ["microphone": .denied])
            #expect(entry.statusReported == reported)
        }
    }

    @Test("a declared permission the report leaves out is unknown")
    func leftOutIsUnknown() async throws {
        try await withHub { hub in
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["camera": .granted]))
            let engine = try await engineWithAlpha1(hub)
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == ["microphone": .unknown])
        }
    }

    @Test("an app that does not report, or is not installed, has no status")
    func optional() async throws {
        try await withHub { hub in
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == [:])

            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))
            await engine.requestStatusReports()
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == [:], "not installed")

            try await engine.install(Fx.alphaID)
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == ["microphone": .granted])
        }
    }

    @Test("asking for reports pings the apps and reads what is there")
    func request() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            hub.system.resetCalls()
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))
            await engine.requestStatusReports()
            #expect(hub.system.calls == [.requestStatusReports])
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == ["microphone": .granted])
        }
    }

    @Test("a report written while the window is open reaches it without asking")
    func live() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            let recorder = await SnapshotRecorder.start(engine)
            defer { recorder.stop() }
            func latest() -> [String: PermissionState]? {
                recorder.snapshots.last?.apps.first { $0.id == Fx.alphaID }?.permissionStates
            }

            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .denied]))
            #expect(await eventually { latest() == ["microphone": .denied] })
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))
            #expect(await eventually { latest() == ["microphone": .granted] })
        }
    }

    @Test("uninstalling removes the report")
    func uninstall() async throws {
        try await withHub { hub in
            let engine = try await engineWithAlpha1(hub)
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))
            try await engine.uninstall(Fx.alphaID, removeData: false)
            #expect(hub.statusStore.load(Fx.alphaID) == nil)
        }
    }

    @Test("a privacy reset removes the report, an ordinary update keeps it")
    func reset() async throws {
        try await withHub { hub in
            try hub.place(try Fx.alphaForeign1, in: hub.applications)
            try serveAlpha(hub, try Fx.alpha1)
            let engine = hub.makeEngine()
            await engine.refresh()
            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))

            #expect(try await engine.install(Fx.alphaID).resetPermissions)
            #expect(hub.statusStore.load(Fx.alphaID) == nil)
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == [:])

            try hub.statusStore.write(StatusReport(id: Fx.alphaID, permissions: ["microphone": .granted]))
            try serveAlpha(hub, try Fx.alpha2)
            await engine.refresh()
            try await engine.install(Fx.alphaID)
            #expect(await engine.entry(Fx.alphaID)?.permissionStates == ["microphone": .granted])
        }
    }
}
}
