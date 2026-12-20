import ApelinCore
import Foundation
import XCTest

final class APIKeyPoolTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = try temporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func pool(
        _ secrets: [String],
        store: KeyPoolStore? = nil,
        account: String = "openai-compatible",
    ) -> APIKeyPool {
        let entries = secrets.enumerated().map { index, secret in
            APIKeyPoolEntry(
                id: index == 0 ? APIKeyPoolCodec.originalID : "k\(index)",
                secret: secret,
                isOriginal: index == 0,
            )
        }
        return APIKeyPool(accountID: account, entries: entries, store: store)
    }

    private struct FakeResponse: Sendable {
        var status: Int
        var text: String
    }

    // MARK: - 编解码与脱敏

    func testCodecKeepsOriginalFirstAndStoresOnlyExtraKeysInExtras() {
        let original = "sk-original-1234"
        let extra = "sk-extra-5678"
        let entries = APIKeyPoolCodec.entries(original: original, extrasValue: nil)
        XCTAssertEqual(entries.map(\.id), [APIKeyPoolCodec.originalID])
        XCTAssertTrue(entries[0].isOriginal)

        var withExtra = entries
        withExtra.append(APIKeyPoolEntry(id: "k1", secret: extra, isOriginal: false))
        let extras = APIKeyPoolCodec.extrasValue(for: withExtra) ?? ""
        XCTAssertFalse(extras.isEmpty)
        XCTAssertFalse(extras.contains(original), "原始密钥不写进 extras")
        XCTAssertTrue(extras.contains(extra))

        let decoded = APIKeyPoolCodec.entries(original: original, extrasValue: extras)
        XCTAssertEqual(decoded.map(\.secret), [original, extra])
        XCTAssertEqual(decoded.map(\.id), [APIKeyPoolCodec.originalID, "k1"])
        XCTAssertEqual(decoded.map(\.isOriginal), [true, false])

        // 坏的 extras 只退回原始密钥，不影响单密钥使用。
        XCTAssertEqual(APIKeyPoolCodec.entries(original: original, extrasValue: "not json").map(\.secret), [original])
        // 新密钥校验拒绝空白和控制字符。
        XCTAssertNil(APIKeyPoolCodec.validatedSecret("  "))
        XCTAssertNil(APIKeyPoolCodec.validatedSecret("sk-abc def"))
        XCTAssertNil(APIKeyPoolCodec.validatedSecret("sk-abc\ndef"))
        XCTAssertEqual(APIKeyPoolCodec.validatedSecret("  sk-abc  "), "sk-abc")
    }

    func testMaskedValueNeverShowsFullKey() {
        let secret = "sk-1234567890abcdef"
        let masked = APIKeyMask.mask(secret)
        XCTAssertEqual(masked, "••••cdef")
        XCTAssertFalse(masked.contains(secret))
        XCTAssertEqual(APIKeyMask.mask("abcd"), "••••")
        XCTAssertEqual(APIKeyMask.mask("abc"), "••••")
        let pool = pool([secret, "sk-second-9999"])
        XCTAssertEqual(pool.usageSnapshot().count, 2)
        XCTAssertEqual(pool.key(atOffset: 0).secret, secret)
    }

    // MARK: - 顺序轮换与失败切换

    func testSuccessUsesCurrentKeyAndKeepsOrder() async throws {
        let pool = pool(["key-a", "key-b", "key-c"])
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in FakeResponse(status: 200, text: key.id) },
            rotationFailure: { _ in nil },
        )
        XCTAssertEqual(result.text, APIKeyPoolCodec.originalID)
        XCTAssertEqual(pool.currentIndex(), 0)
        let usage = pool.usageSnapshot()
        XCTAssertEqual(usage[0].useCount, 1)
        XCTAssertNotNil(usage[0].lastUsedAt)
        XCTAssertEqual(usage[1].useCount, 0)
    }

    func testRotatesOn401ThenStaysOnTheWorkingKey() async throws {
        let pool = pool(["key-a", "key-b", "key-c"])
        let attempts = AttemptCounter()
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in
                await attempts.add(key.id)
                return FakeResponse(status: key.id == APIKeyPoolCodec.originalID ? 401 : 200, text: key.id)
            },
            rotationFailure: { KeyPoolFailureClass.shouldRotate(httpStatus: $0.status) ? KeyPoolFailureClass.reason(httpStatus: $0.status) : nil },
        )
        XCTAssertEqual(result.text, "k1")
        let firstTried = await attempts.snapshot()
        XCTAssertEqual(firstTried, [APIKeyPoolCodec.originalID, "k1"])
        XCTAssertEqual(pool.currentIndex(), 1)

        let usage = pool.usageSnapshot()
        XCTAssertEqual(usage[0].useCount, 0)
        XCTAssertEqual(usage[0].lastFailure?.reason, "HTTP 401")
        XCTAssertEqual(usage[1].useCount, 1)
        XCTAssertNil(usage[1].lastFailure)

        // 下一次请求直接从成功的这一把开始。
        let second = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in FakeResponse(status: 200, text: key.id) },
            rotationFailure: { _ in nil },
        )
        XCTAssertEqual(second.text, "k1")
        XCTAssertEqual(pool.usageSnapshot()[1].useCount, 2)
    }

    func testRotatesOn429And5xxAndNetworkErrors() async throws {
        struct NetworkDown: Error {}
        let pool = pool(["key-a", "key-b", "key-c"])
        let attempts = AttemptCounter()
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in
                await attempts.add(key.id)
                switch key.id {
                case APIKeyPoolCodec.originalID: return FakeResponse(status: 429, text: "rate limited")
                case "k1": return FakeResponse(status: 503, text: "unavailable")
                default: return FakeResponse(status: 200, text: "ok")
                }
            },
            rotationFailure: { KeyPoolFailureClass.shouldRotate(httpStatus: $0.status) ? KeyPoolFailureClass.reason(httpStatus: $0.status) : nil },
        )
        XCTAssertEqual(result.text, "ok")
        let allTried = await attempts.snapshot()
        XCTAssertEqual(allTried, [APIKeyPoolCodec.originalID, "k1", "k2"])
        let usage = pool.usageSnapshot()
        XCTAssertEqual(usage[0].lastFailure?.reason, "HTTP 429")
        XCTAssertEqual(usage[1].lastFailure?.reason, "HTTP 503")
        XCTAssertEqual(usage[2].useCount, 1)

        // 网络错误同样切换，并记录归类后的原因（不含错误文本）。
        let pool2 = pool(["bad", "good"])
        let result2 = try await APIKeyPoolRunner.run(
            pool: pool2,
            attempt: { key in
                if key.secret == "bad" { throw NetworkDown() }
                return FakeResponse(status: 200, text: "ok")
            },
            rotationFailure: { _ in nil },
            isCancellation: { _ in false },
        )
        XCTAssertEqual(result2.text, "ok")
        XCTAssertEqual(pool2.usageSnapshot()[0].lastFailure?.reason, "网络错误")
        XCTAssertEqual(pool2.usageSnapshot()[1].useCount, 1)
    }

    func testNonRotatableStatusDoesNotSwitchKey() async throws {
        let pool = pool(["key-a", "key-b"])
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in FakeResponse(status: 400, text: key.id) },
            rotationFailure: { KeyPoolFailureClass.shouldRotate(httpStatus: $0.status) ? KeyPoolFailureClass.reason(httpStatus: $0.status) : nil },
        )
        XCTAssertEqual(result.text, APIKeyPoolCodec.originalID)
        XCTAssertEqual(pool.usageSnapshot()[0].useCount, 1)
        XCTAssertEqual(pool.currentIndex(), 0)
    }

    func testAllKeysFailingReturnsLastOriginalFailureAndTriesEachOnce() async throws {
        let pool = pool(["key-a", "key-b", "key-c"])
        let attempts = AttemptCounter()
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in
                await attempts.add(key.id)
                return FakeResponse(status: 500, text: "error-" + key.id)
            },
            rotationFailure: { KeyPoolFailureClass.shouldRotate(httpStatus: $0.status) ? KeyPoolFailureClass.reason(httpStatus: $0.status) : nil },
        )
        // 全部失败：把最后一次的原始失败结果交回，且每把只尝试一次，不循环重试。
        XCTAssertEqual(result.text, "error-k2")
        let allTried = await attempts.snapshot()
        XCTAssertEqual(allTried, [APIKeyPoolCodec.originalID, "k1", "k2"])
        XCTAssertEqual(pool.usageSnapshot().map(\.lastFailure?.reason), ["HTTP 500", "HTTP 500", "HTTP 500"])
        XCTAssertEqual(pool.usageSnapshot().map(\.useCount), [0, 0, 0])
    }

    func testAllKeysNetworkErrorsThrowOriginalErrorOnce() async {
        struct NetworkError: Error, Equatable { var code: Int }
        let pool = pool(["key-a", "key-b"])
        let attempts = AttemptCounter()
        do {
            _ = try await APIKeyPoolRunner.run(
                pool: pool,
                attempt: { key in
                    await attempts.add(key.id)
                    throw NetworkError(code: key.id == "k1" ? 2 : 1)
                },
                rotationFailure: { _ in nil },
                isCancellation: { _ in false },
            )
            XCTFail("expected the last original error")
        } catch {
            XCTAssertEqual(error as? NetworkError, NetworkError(code: 2))
        }
        let firstTried = await attempts.snapshot()
        XCTAssertEqual(firstTried, [APIKeyPoolCodec.originalID, "k1"])
    }

    func testSingleKeyPoolBehavesLikeBefore() async throws {
        let pool = pool(["only-key"])
        XCTAssertEqual(pool.keyCount, 1)
        let result = try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: { key in FakeResponse(status: 200, text: key.secret) },
            rotationFailure: { _ in nil },
        )
        XCTAssertEqual(result.text, "only-key")
        XCTAssertEqual(pool.usageSnapshot()[0].useCount, 1)
    }

    // MARK: - 使用记录持久化与并发

    func testUsagePersistsToStoreAndSurvivesReload() async throws {
        let root = try makeRoot()
        let store = KeyPoolStore(root: root)
        let first = pool(["key-a", "key-b"], store: store)
        _ = try await APIKeyPoolRunner.run(
            pool: first,
            attempt: { key in FakeResponse(status: key.id == APIKeyPoolCodec.originalID ? 401 : 200, text: "ok") },
            rotationFailure: { KeyPoolFailureClass.shouldRotate(httpStatus: $0.status) ? KeyPoolFailureClass.reason(httpStatus: $0.status) : nil },
        )
        let reloaded = KeyPoolStore(root: root).state(for: "openai-compatible")
        let primary = try XCTUnwrap(reloaded?.entries.first { $0.id == APIKeyPoolCodec.originalID })
        XCTAssertEqual(primary.lastFailure?.reason, "HTTP 401")
        let second = try XCTUnwrap(reloaded?.entries.first { $0.id == "k1" })
        XCTAssertEqual(second.useCount, 1)
        XCTAssertNotNil(second.lastUsedAt)

        // 另一账号的记录写入时不会丢掉这个账号。
        try store.update(accountID: "deepseek-api-key") { state in
            state.entries = [KeyPoolUsage(id: APIKeyPoolCodec.originalID, useCount: 7)]
        }
        let saved = try XCTUnwrap(store.state(for: "openai-compatible"))
        XCTAssertEqual(saved.entries.first { $0.id == APIKeyPoolCodec.originalID }?.useCount ?? 0, 0)
        XCTAssertEqual(KeyPoolStore(root: root).state(for: "deepseek-api-key")?.entries.first?.useCount, 7)
    }

    func testConcurrentRecordingsDoNotLoseCountsOrCrash() {
        let pool = pool(["key-a", "key-b"])
        let iterations = 200
        DispatchQueue.concurrentPerform(iterations: iterations) { index in
            if index % 2 == 0 {
                pool.recordSuccess(keyID: APIKeyPoolCodec.originalID)
            } else {
                pool.recordFailure(keyID: "k1", reason: "HTTP 429")
            }
        }
        let usage = pool.usageSnapshot()
        XCTAssertEqual(usage[0].useCount, iterations / 2)
        XCTAssertEqual(usage[1].lastFailure?.reason, "HTTP 429")
        // 并发读写游标不产生越界或数据竞争。
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            let start = pool.currentIndex()
            _ = pool.key(from: start, offset: index)
            pool.setCursor(from: start, offset: index)
        }
        XCTAssertTrue((0 ..< pool.keyCount).contains(pool.currentIndex()))
    }
}

private actor AttemptCounter {
    private var values: [String] = []

    func add(_ value: String) {
        values.append(value)
    }

    func snapshot() -> [String] {
        values
    }
}
