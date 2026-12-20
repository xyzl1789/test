@testable import ApelinAgent
import ApelinCore
import Foundation
import KWWKAI
import Testing

@Suite("API Key 池请求级轮换", .serialized)
struct KeyPoolTransportTests {
    private final class RecordingClient: HTTPClient, @unchecked Sendable {
        struct Reply: Sendable {
            var status: Int
            var error: Error?
        }

        private let lock = NSLock()
        private var seen: [String] = []
        private let reply: @Sendable (String) -> Reply

        init(reply: @escaping @Sendable (String) -> Reply) {
            self.reply = reply
        }

        var headers: [String] {
            lock.withLock { seen }
        }

        func stream(
            url: URL, method _: String, headers: [String: String], body _: Data?, cancellation _: CancellationHandle?,
        ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
            let authorization = headers["Authorization"] ?? ""
            lock.withLock { seen.append(authorization) }
            let reply = reply(authorization)
            if let error = reply.error { throw error }
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: ["content-type": "text/event-stream"],
            )!
            return (response, AsyncThrowingStream { $0.finish() })
        }
    }

    private struct NetworkDown: Error, Equatable {}

    private func pool(_ secrets: [String]) -> APIKeyPool {
        let entries = secrets.enumerated().map { index, secret in
            APIKeyPoolEntry(
                id: index == 0 ? APIKeyPoolCodec.originalID : "k\(index)",
                secret: secret,
                isOriginal: index == 0,
            )
        }
        return APIKeyPool(accountID: "test-account", entries: entries)
    }

    @Test
    func `401 429 5xx and network errors switch to the next key and stop after one pass`() async throws {
        let pool = pool(["key-a", "key-b", "key-c"])
        let client = RecordingClient { authorization in
            switch authorization {
            case "Bearer key-a": return .init(status: 401)
            case "Bearer key-b": return .init(status: 429)
            default: return .init(status: 200)
            }
        }
        let transport = KeyPoolHTTPClient(inner: client, pool: pool, scheme: .bearer)
        let (response, _) = try await transport.stream(
            url: URL(string: "https://example.org/v1/chat/completions")!,
            method: "POST",
            headers: ["Authorization": "Bearer stale"],
            body: Data("{}".utf8),
            cancellation: nil,
        )
        #expect(response.statusCode == 200)
        #expect(client.headers == ["Bearer key-a", "Bearer key-b", "Bearer key-c"])
        let usage = pool.usageSnapshot()
        #expect(usage[0].lastFailure?.reason == "HTTP 401")
        #expect(usage[1].lastFailure?.reason == "HTTP 429")
        #expect(usage[2].useCount == 1)
        #expect(pool.currentIndex() == 2)

        // 网络错误也换下一把；全部失败时抛出最后一次的原始错误，并且每把只尝试一次。
        let networkPool = pool(["a", "b"])
        let failing = RecordingClient { _ in .init(status: 0, error: NetworkDown()) }
        let networkTransport = KeyPoolHTTPClient(inner: failing, pool: networkPool, scheme: .bearer)
        do {
            _ = try await networkTransport.stream(
                url: URL(string: "https://example.org/v1/chat/completions")!,
                method: "POST",
                headers: [:],
                body: nil,
                cancellation: nil,
            )
            Issue.record("expected the original network error")
        } catch {
            #expect(error is NetworkDown)
        }
        #expect(failing.headers.count == 2)
        #expect(networkPool.usageSnapshot().allSatisfy { $0.lastFailure?.reason == "网络错误" })
    }

    @Test
    func `all keys failing returns the last original failure without looping`() async throws {
        let pool = pool(["key-a", "key-b"])
        let client = RecordingClient { _ in .init(status: 503) }
        let transport = KeyPoolHTTPClient(inner: client, pool: pool, scheme: .bearer)
        let (response, _) = try await transport.stream(
            url: URL(string: "https://example.org/v1/responses")!,
            method: "POST",
            headers: [:],
            body: nil,
            cancellation: nil,
        )
        #expect(response.statusCode == 503)
        #expect(client.headers.count == 2)
        #expect(pool.usageSnapshot().map(\.lastFailure?.reason) == ["HTTP 503", "HTTP 503"])
    }

    @Test
    func `single key pool keeps the previous single-key behavior`() async throws {
        let pool = pool(["only-key"])
        let client = RecordingClient { _ in .init(status: 401) }
        let transport = KeyPoolHTTPClient(inner: client, pool: pool, scheme: .bearer)
        let (response, _) = try await transport.stream(
            url: URL(string: "https://example.org/v1/chat/completions")!,
            method: "POST",
            headers: ["Authorization": "Bearer old"],
            body: nil,
            cancellation: nil,
        )
        #expect(response.statusCode == 401)
        #expect(client.headers == ["Bearer only-key"])
    }

    @Test
    func `api key header scheme replaces the header case-insensitively`() async throws {
        let check = RecordingHeadersClient()
        let transport = KeyPoolHTTPClient(
            inner: check,
            pool: pool(["key-x"]),
            scheme: .apiKeyHeader(name: "X-Api-Key"),
        )
        _ = try await transport.stream(
            url: URL(string: "https://example.org/v1/messages")!,
            method: "POST",
            headers: ["x-api-key": "stale"],
            body: nil,
            cancellation: nil,
        )
        #expect(check.headers["X-Api-Key"] == "key-x")
        #expect(check.headers["x-api-key"] == nil)
    }

    private final class RecordingHeadersClient: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var last: [String: String] = [:]

        var headers: [String: String] { lock.withLock { last } }

        func stream(
            url: URL, method _: String, headers: [String: String], body _: Data?, cancellation _: CancellationHandle?,
        ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
            lock.withLock { last = headers }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, AsyncThrowingStream { $0.finish() })
        }
    }
}
