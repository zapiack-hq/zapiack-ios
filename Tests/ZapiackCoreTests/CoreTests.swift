import XCTest
@testable import ZapiackCore

final class PayloadTests: XCTestCase {
    func testReadsTheServiceBlock() throws {
        let block = try XCTUnwrap(PushBlock(userInfo: apnsUserInfo))
        XCTAssertEqual(block.m, "msg_1")
        XCTAssertEqual(block.d, "del_1")
        XCTAssertEqual(block.t, PushBlock.Tracking(w: 45, s: true))
        XCTAssertEqual(block.a?.first?.id, "track")
    }

    func testIgnoresPushesThatAreNotOurs() {
        XCTAssertNil(PushBlock(userInfo: ["aps": ["alert": "hi"]]))
        XCTAssertNil(PushBlock(userInfo: ["zapiack": "nope"]))
        XCTAssertNil(PushBlock(userInfo: ["zapiack": ["m": "", "d": ""]]))
    }

    func testPicturesMustBeHttps() {
        func url(_ s: String?) -> URL? { Processing.imageURL(from: PushBlock(m: "m", d: "d", i: s)) }
        XCTAssertNotNil(url("https://cdn.example.test/a.png"))
        XCTAssertNil(url("http://cdn.example.test/a.png"))
        XCTAssertNil(url("file:///etc/passwd"))
        XCTAssertNil(url("https://"))
        XCTAssertNil(url(nil))
    }

    func testScriptLinksAreNotHandedOver() {
        XCTAssertNil(Processing.link(from: "javascript:alert(1)"))
        XCTAssertNil(Processing.link(from: "file:///x"))
        XCTAssertEqual(Processing.link(from: "myshop://orders/1")?.absoluteString, "myshop://orders/1")
        XCTAssertNil(Processing.link(from: nil))
    }

    func testImageTypeFollowsTheResponseThenTheAddress() {
        XCTAssertEqual(ImageFile.kind(mimeType: "image/jpeg", url: URL(string: "https://x.test/a")!)?.fileExtension, "jpg")
        XCTAssertEqual(ImageFile.kind(mimeType: nil, url: URL(string: "https://x.test/a.png")!)?.fileExtension, "png")
        XCTAssertNil(ImageFile.kind(mimeType: "text/html", url: URL(string: "https://x.test/page")!))
    }
}

final class TapTests: XCTestCase {
    let at = Date(timeIntervalSince1970: 1_800_000_000)

    func testBodyTapReportsClickedAndOpensTheWindow() throws {
        let block = try XCTUnwrap(PushBlock(userInfo: apnsUserInfo))
        let result = try XCTUnwrap(Processing.tap(block: block, actionIdentifier: Processing.defaultIdentifier, at: at))
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events[0].type, .clicked)
        XCTAssertEqual(result.events[0].name, "order_opened")
        XCTAssertEqual(result.events[0].sessionId, result.session.sessionId)
        XCTAssertEqual(result.session.windowMinutes, 45)
        XCTAssertTrue(result.session.screens)
        XCTAssertEqual(result.tap.link?.absoluteString, "myshop://orders/ord_789")
        XCTAssertEqual(result.tap.event, "order_opened")
    }

    func testButtonTapReportsTheActionAndItsOwnLink() throws {
        let block = try XCTUnwrap(PushBlock(userInfo: apnsUserInfo))
        let result = try XCTUnwrap(Processing.tap(block: block, actionIdentifier: "track", at: at))
        XCTAssertEqual(result.events[0].type, .action)
        XCTAssertEqual(result.events[0].actionId, "track")
        XCTAssertEqual(result.tap.link?.absoluteString, "myshop://orders/ord_789/track")
        XCTAssertEqual(result.tap.event, "track_clicked")
    }

    func testDismissAndUnknownButtonsReportNothing() throws {
        let block = try XCTUnwrap(PushBlock(userInfo: apnsUserInfo))
        XCTAssertNil(Processing.tap(block: block, actionIdentifier: Processing.dismissIdentifier, at: at))
        XCTAssertNil(Processing.tap(block: block, actionIdentifier: "made-up", at: at))
    }

    func testDefaultWindowMatchesTheWebSdk() {
        let block = PushBlock(m: "m", d: "d")
        let result = Processing.tap(block: block, actionIdentifier: Processing.defaultIdentifier, at: at)
        XCTAssertEqual(result?.session.windowMinutes, 30)
        XCTAssertEqual(result?.session.screens, false)
    }

    func testReceivedEventCarriesOnlyTheDelivery() {
        let event = Processing.receivedEvent(for: PushBlock(m: "m", d: "del_9"), at: at)
        XCTAssertEqual(event.type, .received)
        XCTAssertEqual(event.deliveryId, "del_9")
        XCTAssertNil(event.sessionId)
    }
}

final class EventShapeTests: XCTestCase {
    func testEncodesTheFieldsTheServiceExpects() throws {
        let event = SdkEvent(type: .custom, deliveryId: "d", sessionId: "s", name: "bought", properties: ["total": .number(12.5), "gift": .bool(true), "note": .null])
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "custom")
        XCTAssertEqual(json["deliveryId"] as? String, "d")
        XCTAssertEqual((json["properties"] as? [String: Any])?["total"] as? Double, 12.5)
        XCTAssertTrue((json["properties"] as? [String: Any])?["note"] is NSNull)
        XCTAssertNotNil(ISO8601DateFormatter.withFraction.date(from: json["at"] as! String))
        XCTAssertNil(json["actionId"])
    }

    func testEveryEventHasItsOwnId() {
        XCTAssertNotEqual(SdkEvent(type: .received, deliveryId: "d").clientEventId, SdkEvent(type: .received, deliveryId: "d").clientEventId)
    }
}

final class QueueTests: XCTestCase {
    func testKeepsOrderEvenInTheSameMillisecond() {
        let queue = EventQueue(directory: tempDir())
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        for n in 0..<5 { queue.add(SdkEvent(type: .custom, deliveryId: "d", name: "e\(n)", at: at), now: at) }
        XCTAssertEqual(queue.pending().map { $0.event.name }, ["e0", "e1", "e2", "e3", "e4"])
    }

    func testTwoWritersDoNotLoseEachOthersEvents() async {
        let dir = tempDir()
        let app = EventQueue(directory: dir)
        let ext = EventQueue(directory: dir)
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<40 {
                group.addTask { (n % 2 == 0 ? app : ext).add(SdkEvent(type: .received, deliveryId: "d\(n)")) }
            }
        }
        XCTAssertEqual(app.count, 40)
    }

    func testFlushSendsInBatchesAndEmptiesTheQueue() async {
        let queue = EventQueue(directory: tempDir())
        for n in 0..<250 { queue.add(SdkEvent(type: .received, deliveryId: "d\(n)")) }
        let transport = FakeTransport()
        let ok = await queue.flush(using: SdkApi(config: config, transport: transport))
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual((transport.bodies()[0]["events"] as? [Any])?.count, 100)
    }

    func testFailureKeepsEventsForALaterTry() async {
        let queue = EventQueue(directory: tempDir())
        queue.add(SdkEvent(type: .received, deliveryId: "d"))
        let transport = FakeTransport()
        transport.failWithError = true
        let ok = await queue.flush(using: SdkApi(config: config, transport: transport))
        XCTAssertFalse(ok)
        XCTAssertEqual(queue.count, 1)
    }

    func testBusyAnswersAreRetriedButRefusalsAreDropped() async {
        let queue = EventQueue(directory: tempDir())
        queue.add(SdkEvent(type: .received, deliveryId: "d"))
        let transport = FakeTransport()
        transport.responses = [(429, "{}")]
        _ = await queue.flush(using: SdkApi(config: config, transport: transport))
        XCTAssertEqual(queue.count, 1)
        transport.responses = [(401, "{}")]
        _ = await queue.flush(using: SdkApi(config: config, transport: transport))
        XCTAssertEqual(queue.count, 0)
    }

    func testEventsOlderThanTheServiceAcceptsAreDiscarded() async {
        let queue = EventQueue(directory: tempDir())
        let old = Date().addingTimeInterval(-7 * 24 * 3600)
        queue.add(SdkEvent(type: .received, deliveryId: "old", at: old), now: old)
        let transport = FakeTransport()
        _ = await queue.flush(using: SdkApi(config: config, transport: transport))
        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertEqual(queue.count, 0)
    }

    func testTheQueueIsBounded() {
        let queue = EventQueue(directory: tempDir())
        for n in 0..<(EventQueue.maxEvents + 20) { queue.add(SdkEvent(type: .received, deliveryId: "d\(n)")) }
        XCTAssertEqual(queue.count, EventQueue.maxEvents)
        XCTAssertEqual(queue.pending().first?.event.deliveryId, "d20")
    }

    func testUnreadableFilesAreRemoved() throws {
        let dir = tempDir()
        let queue = EventQueue(directory: dir)
        try Data("not json".utf8).write(to: dir.appendingPathComponent("000-bad.json"))
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 0)
    }
}

final class ApiTests: XCTestCase {
    func testRequestsCarryTheKeyAndGoToTheSdkPaths() async throws {
        let transport = FakeTransport()
        try await SdkApi(config: config, transport: transport).register(DeviceRegistration(installationId: "install-1", token: "abc"))
        let request = transport.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/v1/push/sdk/devices")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Zapiack-App-Key"), "pk_test_123")
    }

    func testUserLinkIsAbsentSetOrNull() throws {
        func json(_ user: String??) throws -> [String: Any] {
            let data = try JSONEncoder().encode(DeviceRegistration(installationId: "i", token: "t", externalUserId: user))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertFalse(try json(nil).keys.contains("externalUserId"))
        XCTAssertEqual(try json(.some("u1"))["externalUserId"] as? String, "u1")
        XCTAssertTrue(try json(.some(nil))["externalUserId"] is NSNull)
    }

    func testFailedRegistrationThrows() async {
        let transport = FakeTransport()
        transport.responses = [(400, "{}")]
        do {
            try await SdkApi(config: config, transport: transport).register(DeviceRegistration(installationId: "i", token: "t"))
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? ZapiackError, .registrationFailed(status: 400))
        }
    }
}

final class ClientTests: XCTestCase {
    var transport: FakeTransport!
    var storage: MemoryStorage!
    var clock: Date!
    var client: PushClient!

    override func setUp() {
        transport = FakeTransport()
        storage = MemoryStorage()
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        client = PushClient(config: config, storage: storage, queue: EventQueue(directory: tempDir()), transport: transport, now: { self.clock })
    }

    func testRegistersTheTokenAsHex() async throws {
        client.setDeviceToken(Data([0x0a, 0xff, 0x01]))
        try await client.register(permission: "granted", environment: "sandbox", appVersion: "2.0")
        let body = transport.bodies()[0]
        XCTAssertEqual(body["token"] as? String, "0aff01")
        XCTAssertEqual(body["environment"] as? String, "sandbox")
        XCTAssertEqual(body["platform"] as? String, "ios")
    }

    func testSendsTheLiveActivityTokenOnlyOnceTheAppHasOne() async throws {
        client.setDeviceToken(Data([1]))
        try await client.register(permission: "granted", environment: "production", appVersion: nil)
        XCTAssertNil(transport.bodies()[0]["liveActivityToken"])
        client.setLiveActivityToken(Data([0xab, 0x01, 0xff]))
        try await client.register(permission: "granted", environment: "production", appVersion: nil)
        XCTAssertEqual(transport.bodies()[1]["liveActivityToken"] as? String, "ab01ff")
    }

    func testNothingIsSentWithoutAToken() async throws {
        try await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testUserChangeIsSentOnceAndSignOutIsExplicit() async throws {
        client.setDeviceToken(Data([1]))
        client.login("user_1")
        try await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertEqual(transport.bodies()[0]["externalUserId"] as? String, "user_1")
        try await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertFalse(transport.bodies()[1].keys.contains("externalUserId"))
        client.logout()
        try await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertTrue(transport.bodies()[2]["externalUserId"] is NSNull)
    }

    func testUserChangeSurvivesAFailedRegistration() async {
        client.setDeviceToken(Data([1]))
        client.login("user_1")
        transport.responses = [(500, "{}")]
        _ = try? await client.register(permission: nil, environment: "production", appVersion: nil)
        try? await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertEqual(transport.bodies()[1]["externalUserId"] as? String, "user_1")
    }

    func testTagsAreKeptAndMerged() async throws {
        client.setDeviceToken(Data([1]))
        client.addTags(["plan": .string("pro"), "age": .number(3)])
        client.addTags(["plan": .string("team")])
        client.removeTags(["age"])
        try await client.register(permission: nil, environment: "production", appVersion: nil)
        XCTAssertEqual(transport.bodies()[0]["tags"] as? [String: String], ["plan": "team"])
    }

    func testTapOpensAWindowAndScreensAreCreditedInsideIt() throws {
        XCTAssertNotNil(client.handleResponse(userInfo: apnsUserInfo, actionIdentifier: Processing.defaultIdentifier))
        client.screen("/orders")
        client.screen("/orders/ord_789")
        let events = client.queue.pending().map(\.event)
        XCTAssertEqual(events.map(\.type), [.clicked, .screen, .screen])
        XCTAssertNil(events[1].previousScreen)
        XCTAssertEqual(events[2].previousScreen, "/orders")
        XCTAssertEqual(events[1].sessionId, events[0].sessionId)
    }

    func testNothingIsCreditedAfterTheWindowCloses() {
        _ = client.handleResponse(userInfo: apnsUserInfo, actionIdentifier: Processing.defaultIdentifier)
        clock = clock.addingTimeInterval(46 * 60)
        client.screen("/late")
        client.track("late_goal")
        XCTAssertEqual(client.queue.count, 1)
    }

    func testScreensAreSkippedWhenThePushDidNotAskForThem() {
        var info = apnsUserInfo
        info["zapiack"] = ["m": "m", "d": "d"]
        _ = client.handleResponse(userInfo: info, actionIdentifier: Processing.defaultIdentifier)
        client.screen("/x")
        client.track("goal")
        XCTAssertEqual(client.queue.pending().map(\.event.type), [.clicked, .custom])
    }

    func testTheLatestTapWins() {
        _ = client.handleResponse(userInfo: apnsUserInfo, actionIdentifier: Processing.defaultIdentifier)
        var other = apnsUserInfo
        other["zapiack"] = ["m": "m2", "d": "del_2", "t": ["s": true]] as [String: Any]
        _ = client.handleResponse(userInfo: other, actionIdentifier: Processing.defaultIdentifier)
        client.track("bought")
        XCTAssertEqual(client.queue.pending().last?.event.deliveryId, "del_2")
    }

    func testForeignAndDismissedNotificationsAreIgnored() {
        XCTAssertNil(client.handleResponse(userInfo: ["aps": [:]], actionIdentifier: Processing.defaultIdentifier))
        XCTAssertNil(client.handleResponse(userInfo: apnsUserInfo, actionIdentifier: Processing.dismissIdentifier))
        XCTAssertEqual(client.queue.count, 0)
    }

    func testTracksNothingWithoutATap() {
        XCTAssertFalse(client.track("goal"))
        client.screen("/x")
        XCTAssertEqual(client.queue.count, 0)
    }

    /// The wrappers hand this answer to Dart and JavaScript, which cannot take "nothing": it has to be a real yes or no.
    func testTrackSaysWhetherAPushGotTheCredit() {
        XCTAssertFalse(client.track("before_any_tap"))
        _ = client.handleResponse(userInfo: apnsUserInfo, actionIdentifier: Processing.defaultIdentifier)
        XCTAssertTrue(client.track("purchase_completed", properties: ["total": .number(49)]))
        clock = clock.addingTimeInterval(46 * 60)
        XCTAssertFalse(client.track("after_the_window"))
    }
}

final class StorageTests: XCTestCase {
    func testInstallationIdIsMadeOnceAndKept() {
        let storage = MemoryStorage()
        XCTAssertEqual(SharedState.installationId(in: storage), SharedState.installationId(in: storage))
    }

    func testTheExtensionOnlyLoadsWhatTheAppSaved() {
        let storage = MemoryStorage()
        XCTAssertNil(SharedState.load(from: storage))
        SharedState.save(appKey: "sk_wrong", baseUrl: SharedState.defaultBaseUrl, in: storage)
        XCTAssertNil(SharedState.load(from: storage), "a secret key must never be accepted")
        SharedState.save(appKey: "pk_ok", baseUrl: SharedState.defaultBaseUrl, in: storage)
        XCTAssertEqual(SharedState.load(from: storage)?.appKey, "pk_ok")
    }
}
