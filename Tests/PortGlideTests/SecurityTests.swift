import Darwin
import Foundation
import Network
import Testing
@testable import PortGlide

@Test func rejectsOptionsAndKeepsValidTargets() throws {
    var profile = ServerProfile.example
    for invalid in ["-e", "--help", "a;echo", "example.com\n", ".example", "example..com"] {
        profile.rdpTargetHost = invalid
        #expect(throws: ProfileValidationError.invalidTargetHost) { try profile.validated() }
    }
    profile.rdpTargetHost = "desktop.example"
    profile.remoteVPNService = "--all"
    #expect(throws: ProfileValidationError.invalidServiceName) { try profile.validated() }
    profile.remoteVPNService = "openvpn-client@client"
    #expect(try profile.validated().rdpTargetHost == "desktop.example")
    profile.rdpTargetHost = "::1"
    #expect(try profile.validated().rdpTargetHost == "::1")
}

@Test func privateStateHasOwnerOnlyPermissionsAndRejectsLinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("state.json")
    let bytes = Data("synthetic".utf8)
    try PrivateFile.write(bytes, to: file)
    #expect(try PrivateFile.read(file) == bytes)
    for (url, mode) in [(root, 0o700), (file, 0o600)] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == mode)
    }
    let link = root.appendingPathComponent("other.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    #expect(throws: (any Error).self) { try PrivateFile.read(link) }
    #expect(throws: (any Error).self) { try PrivateFile.write(Data(), to: link) }
    #expect(try PrivateFile.read(file) == bytes)
}

@MainActor
@Test func removingAndResettingProfilesRevokesTheirCredentials() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var removed: [UUID] = []
    var reject = false
    let store = ProfileStore(fileURL: root.appendingPathComponent("profiles.json"),
                            backupFileURL: root.appendingPathComponent("profiles.backup.json"),
                            removeCredentials: { id in
        if reject { throw CocoaError(.fileWriteNoPermission) }
        removed.append(id)
    })
    var profile = ServerProfile.example
    profile.id = UUID()
    try store.upsert(profile)
    reject = true
    #expect(throws: (any Error).self) { try store.remove(profile) }
    #expect(store.profiles.contains(profile))
    reject = false
    try store.remove(profile)
    #expect(removed == [profile.id])
    #expect(!store.profiles.contains(profile))
    try store.resetDefaults()
    #expect(removed.contains(ServerProfile.example.id))
}

@Test func onlyTheReviewedDiscordSourcesCanBeElevated() throws {
    let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for (name, _) in DiscordHelperIntegrity.resources {
        try FileManager.default.copyItem(at: project.appendingPathComponent("scripts/\(name).py"),
                                         to: root.appendingPathComponent("\(name).py"))
    }
    #expect(try DiscordHelperIntegrity.load(from: root).count == 3)
    try Data("modified".utf8).write(to: root.appendingPathComponent("discord_route.py"))
    #expect(throws: (any Error).self) { try DiscordHelperIntegrity.load(from: root) }
}

@Test func commandRunnerDrainsLargeOutputAndInput() async throws {
    let runner = CommandRunner()
    let input = Data(repeating: 97, count: 128 * 1024)
    let response = try await runner.run("/bin/cat", arguments: [], input: input, timeout: 5)
    #expect(response.status == 0)
    #expect(Data(response.output.utf8) == input)
    let oversized = try await runner.run("/usr/bin/head", arguments: ["-c", "131072", "/dev/zero"], timeout: 5)
    #expect(oversized.output.utf8.count == 131072)
}

@Test func commandRunnerTimesOutAndRejectsExcessOutput() async throws {
    let runner = CommandRunner()
    await #expect(throws: CommandError.self) {
        try await runner.run("/bin/sleep", arguments: ["5"], timeout: 0.10)
    }
    await #expect(throws: CommandError.self) {
        try await runner.run("/usr/bin/head", arguments: ["-c", "300000", "/dev/zero"], timeout: 5)
    }
    #expect(try await runner.run("/usr/bin/true", arguments: [], timeout: 2).status == 0)
}

@Test func socketIdentityRequiresExactDirectionAndOwner() {
    let report = "p100\nu501\nf9\nn127.0.0.1:1111->127.0.0.1:2222\np101\nu501\nf4\nn127.0.0.1:2222->127.0.0.1:1111\n"
    #expect(LocalPeerAccess.socketOwner(in: report, source: 1111, destination: 2222, uid: 501) == 100)
    #expect(LocalPeerAccess.socketOwner(in: report, source: 2222, destination: 1111, uid: 501) == 101)
    #expect(LocalPeerAccess.socketOwner(in: report, source: 1111, destination: 2222, uid: 502) == nil)
    #expect(LocalPeerAccess.socketOwner(in: report + "p999\nu501\nn127.0.0.1:1111->127.0.0.1:2222\n",
                                      source: 1111, destination: 2222, uid: 501) == nil)
}

@Test func accountTrustModeRequiresExplicitStoredChoice() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("proxy-access-policy")
    #expect(PeerAccessPolicy.mode(at: file) == nil)
    try PrivateFile.write(Data("trust-current-user\n".utf8), to: file)
    #expect(PeerAccessPolicy.mode(at: file) == true)
    try PrivateFile.write(Data("confirm-applications\n".utf8), to: file)
    #expect(PeerAccessPolicy.mode(at: file) == false)
    try PrivateFile.write(Data("unexpected".utf8), to: file)
    #expect(PeerAccessPolicy.mode(at: file) == nil)
}

@Test func signedPermissionsAreBoundToCodeVersionAndProfile() {
    let scope = "proxy:00000000-0000-0000-0000-000000000001"
    let path = "/Applications/Example.app/Contents/MacOS/Example"
    let signature = """
    CodeDirectory flags=0x10000(runtime)
    Identifier=example
    TeamIdentifier=ABCDEFGHIJ
    CDHash=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    """
    let key = LocalPeerAccess.signedApprovalKey(path: path, signature: signature, scope: scope)
    #expect(key == "proxy-202286d8ff1913ea068c65aa27208904cc3963430029287efbca79541fd8a0a9")
    #expect(key == LocalPeerAccess.signedApprovalKey(path: path, signature: signature, scope: scope))
    #expect(key != LocalPeerAccess.signedApprovalKey(path: path, signature: signature.replacingOccurrences(of: "aaaaaaaa", with: "bbbbbbbb"), scope: scope))
    #expect(key != LocalPeerAccess.signedApprovalKey(path: path, signature: signature, scope: scope.replacingOccurrences(of: "proxy:", with: "rdp:")))
    #expect(LocalPeerAccess.signedApprovalKey(path: "/usr/bin/python3", signature: signature, scope: scope) == nil)
    #expect(LocalPeerAccess.signedApprovalKey(path: path, signature: signature.replacingOccurrences(of: "ABCDEFGHIJ", with: "not set"), scope: scope) == nil)
}

@Test func rejectsAmbiguousHTTPAuthorities() {
    for target in ["[::1]:bad", "[::1]junk", ":443", "-option:443"] {
        let request = Data("CONNECT \(target) HTTP/1.1\r\n\r\n".utf8)
        #expect(throws: HTTPProxyBridgeError.self) { try HTTPProxyRequest.parse(request) }
    }
}

@Test func plainHTTPRejectsCrossDestinationPipeliningAndAmbiguousFraming() throws {
    let first = "GET http://personal.example/ HTTP/1.1\r\nHost: personal.example\r\n\r\n"
    let second = "GET http://work.example/ HTTP/1.1\r\nHost: work.example\r\n\r\n"
    #expect(throws: HTTPProxyBridgeError.self) { try HTTPProxyRequest.parse(Data((first + second).utf8)) }
    #expect(throws: HTTPProxyBridgeError.self) {
        try HTTPProxyRequest.parse(Data("GET http://personal.example/ HTTP/1.1\r\nHost: work.example\r\n\r\n".utf8))
    }
    #expect(throws: HTTPProxyBridgeError.self) {
        try HTTPProxyRequest.parse(Data("POST http://personal.example/ HTTP/1.1\r\nHost: personal.example\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
    }
    let request = try HTTPProxyRequest.parse(Data("POST http://personal.example/ HTTP/1.1\r\nHost: personal.example\r\nContent-Length: 3\r\n\r\na".utf8))
    var body = try #require(request.body)
    #expect(!body.complete)
    try body.consume(Data("bc".utf8))
    #expect(body.complete)
    #expect(throws: HTTPProxyBridgeError.self) { try body.consume(Data(second.utf8)) }
    #expect(String(decoding: try #require(request.upstreamPayload), as: UTF8.self).contains("Connection: close"))
}

@Test func chunkedRequestCompletesAtTheExactBoundary() throws {
    let request = try HTTPProxyRequest.parse(Data("POST http://example.com/ HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n3\r\na".utf8))
    var body = try #require(request.body)
    try body.consume(Data("bc\r\n0\r\n".utf8))
    #expect(!body.complete)
    try body.consume(Data("\r\n".utf8))
    #expect(body.complete)
    #expect(throws: HTTPProxyBridgeError.self) { try body.consume(Data("GET / HTTP/1.1\r\n\r\n".utf8)) }
}

@MainActor
@Test func legacySemanticValidationFailureDoesNotReplaceProfiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let primary = root.appendingPathComponent("profiles.json"), backup = root.appendingPathComponent("profiles.backup.json")
    var legacy = ServerProfile.example
    legacy.rdpTargetHost = "-invalid"
    let original = try JSONEncoder().encode([legacy])
    try PrivateFile.write(original, to: primary)
    try PrivateFile.write(original, to: backup)
    let store = ProfileStore(fileURL: primary, backupFileURL: backup)
    #expect(store.profiles == [legacy])
    #expect(try PrivateFile.read(primary) == original)
    #expect(try PrivateFile.read(backup) == original)
    #expect(store.persistenceError != nil)
}

@MainActor
@Test func backupFailureDoesNotReplaceCurrentPrimary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let primary = root.appendingPathComponent("profiles.json"), backup = root.appendingPathComponent("profiles.backup.json")
    var current = ServerProfile.example
    current.name = "Current"
    let original = try JSONEncoder().encode([current])
    try PrivateFile.write(original, to: primary)
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
    let store = ProfileStore(fileURL: primary, backupFileURL: backup)
    #expect(store.profiles == [current])
    #expect(try PrivateFile.read(primary) == original)
    #expect(store.persistenceError != nil)
}
