import XCTest
@testable import ZapdropAppModel
@testable import ZapdropCore
@testable import ZapdropMock

@MainActor
final class DeleteTests: XCTestCase {
    private func makeModel(_ phone: MockPhone) async -> AppModel<FakeImage> {
        let model = AppModel<FakeImage>(backend: MockDeviceBackend(phones: [phone]), isMock: true, store: InMemoryStore(),
                                        decodeThumbnail: { _ in nil })
        model.start()
        await waitUntil { model.monitor.state.isReady && !model.browser.items.isEmpty }
        return model
    }

    private func phone() -> (MockPhone, StorageID) {
        let phone = MockPhone(summary: DeviceSummary(id: DeviceID("delete-test"), manufacturer: "Test", model: "Phone"))
        let storage = phone.addStorage("Internal", capacity: 1 << 30, free: 1 << 29)
        return (phone, storage)
    }

    func testAskingDeletesNothingUntilConfirmed() async throws {
        let (phone, storage) = phone()
        phone.addFile("keep.jpg", storage: storage, size: 10)
        let model = await makeModel(phone)
        defer { model.stop() }
        let item = try XCTUnwrap(model.browser.items.first)

        model.requestDelete([item])

        XCTAssertEqual(model.deleteRequest, [item], "the confirmation is waiting")
        XCTAssertNotNil(phone.item(named: "keep.jpg"), "nothing is deleted by asking")
        XCTAssertEqual(phone.deletesFinished, 0)
    }

    func testConfirmedFilesAreDeletedAndOthersAreLeftAlone() async throws {
        let (phone, storage) = phone()
        phone.addFile("a.jpg", storage: storage, size: 10)
        phone.addFile("b.jpg", storage: storage, size: 20)
        phone.addFile("c.jpg", storage: storage, size: 30)
        let model = await makeModel(phone)
        defer { model.stop() }
        await waitUntil { model.browser.items.count == 3 }
        let doomed = model.browser.items.filter { $0.name != "b.jpg" }

        await model.deleteFromPhone(doomed)

        XCTAssertNil(phone.item(named: "a.jpg"))
        XCTAssertNil(phone.item(named: "c.jpg"))
        XCTAssertEqual(phone.item(named: "b.jpg")?.size, 20, "only what was picked is deleted")
        XCTAssertNil(model.notice)
        XCTAssertNil(model.deleteRequest)
        await waitUntil { model.browser.items.map(\.name) == ["b.jpg"] }
    }

    func testAFolderGoesWithEverythingInside() async throws {
        let (phone, storage) = phone()
        let album = phone.addFolder("Album", storage: storage)
        let inner = phone.addFolder("Inner", in: album, storage: storage)
        phone.addFile("one.jpg", in: album, storage: storage, size: 1)
        phone.addFile("two.jpg", in: inner, storage: storage, size: 2)
        phone.addFile("outside.jpg", storage: storage, size: 3)
        let model = await makeModel(phone)
        defer { model.stop() }
        let folder = try XCTUnwrap(model.browser.items.first { $0.name == "Album" })

        await model.deleteFromPhone([folder])

        XCTAssertNil(phone.item(named: "Album"))
        XCTAssertNil(phone.node(inner))
        XCTAssertNotNil(phone.item(named: "outside.jpg"))
    }

    func testAFileThePhoneRefusesIsReportedAndTheRestStillGo() async throws {
        let (phone, storage) = phone()
        let stubborn = phone.addFile("stubborn.jpg", storage: storage, size: 10)
        phone.addFile("easy.jpg", storage: storage, size: 10)
        phone.inject(MockPhone.Fault(.permissionDenied, failures: nil), for: stubborn)
        let model = await makeModel(phone)
        defer { model.stop() }
        await waitUntil { model.browser.items.count == 2 }

        await model.deleteFromPhone(model.browser.items)

        XCTAssertNotNil(phone.item(named: "stubborn.jpg"), "still there")
        XCTAssertNil(phone.item(named: "easy.jpg"), "the others were deleted")
        XCTAssertEqual(model.notice?.title, "1 item wasn't deleted")
    }

    func testNoDeletingWhileACopyToThePhoneIsRunning() async throws {
        let (phone, storage) = phone()
        phone.addFile("a.jpg", storage: storage, size: 10)
        phone.bytesPerSecond = 50_000 // slow, so the upload is still going
        let model = await makeModel(phone)
        defer { model.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zapdrop-del-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = folder.appendingPathComponent("big.bin")
        try Data(repeating: 1, count: 2_000_000).write(to: big)

        model.copyToPhone([big])
        XCTAssertTrue(model.uploads.isActive)
        XCTAssertFalse(model.canDeleteFromPhone)
        let item = try XCTUnwrap(model.browser.items.first)
        model.requestDelete([item])
        XCTAssertNil(model.deleteRequest, "not even asked")
        await model.deleteFromPhone([item])
        XCTAssertNotNil(phone.item(named: "a.jpg"))
        model.uploads.cancel()
        await waitUntil { !model.uploads.isActive }
    }
}
