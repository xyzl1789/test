import ApelinCore
import Foundation
import KWWKAI

/// 进程内按账号共享的密钥池：同一账号的多个会话/请求共用一份游标与使用记录。
/// 密钥只在内存里（来自钥匙串凭据），落盘的只有 `KeyPoolStore` 的计数与失败原因。
final class KeyPoolRuntime: @unchecked Sendable {
    static let shared = KeyPoolRuntime()
    private let lock = NSLock()
    private var pools: [String: APIKeyPool] = [:]

    func pool(accountID: String, entries: [APIKeyPoolEntry]) -> APIKeyPool {
        lock.lock()
        defer { lock.unlock() }
        if let existing = pools[accountID], existing.matches(entries: entries) {
            return existing
        }
        let store = KeyPoolStore(root: ApelinDataRoot.current.url)
        let pool = APIKeyPool(accountID: accountID, entries: entries, store: store)
        pools[accountID] = pool
        return pool
    }
}

/// 每次请求前按当前密钥重写认证头/查询参数，并在可轮换的失败（401、429、5xx、
/// 网络错误）出现时换池中下一把密钥；每把密钥最多尝试一次，全部失败时把最后
/// 一次的结果或原始错误交回调用方，不再重试。
final class KeyPoolHTTPClient: HTTPClient, @unchecked Sendable {
    let inner: any HTTPClient
    let pool: APIKeyPool
    let scheme: AuthScheme

    init(inner: any HTTPClient, pool: APIKeyPool, scheme: AuthScheme) {
        self.inner = inner
        self.pool = pool
        self.scheme = scheme
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await rotate { key in
            let prepared = self.prepare(key: key, url: url, headers: headers)
            return try await self.inner.stream(
                url: prepared.url,
                method: method,
                headers: prepared.headers,
                body: body,
                cancellation: cancellation,
            )
        }
    }

    func stream(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        cancellation: CancellationHandle?,
        timeoutSeconds: TimeInterval,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await rotate { key in
            let prepared = self.prepare(key: key, url: url, headers: headers)
            return try await self.inner.stream(
                url: prepared.url,
                method: method,
                headers: prepared.headers,
                body: body,
                cancellation: cancellation,
                timeoutSeconds: timeoutSeconds,
            )
        }
    }

    private func rotate(
        attempt: @escaping @Sendable (APIKeyPool.Key) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>),
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await APIKeyPoolRunner.run(
            pool: pool,
            attempt: attempt,
            rotationFailure: { response in
                let status = response.0.statusCode
                return KeyPoolFailureClass.shouldRotate(httpStatus: status)
                    ? KeyPoolFailureClass.reason(httpStatus: status)
                    : nil
            },
            isCancellation: { error in
                error is CancellationError || Task.isCancelled
            },
        )
    }

    private func prepare(
        key: APIKeyPool.Key,
        url: URL,
        headers: [String: String],
    ) -> (url: URL, headers: [String: String]) {
        var headers = headers
        var url = url
        switch scheme {
        case .bearer:
            setHeader("Authorization", value: "Bearer \(key.secret)", in: &headers)
        case let .apiKeyHeader(name):
            setHeader(name, value: key.secret, in: &headers)
        case let .queryKey(name):
            if var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let items = components.queryItems
            {
                components.queryItems = items.map { item in
                    item.name == name ? URLQueryItem(name: item.name, value: key.secret) : item
                }
                if let updated = components.url { url = updated }
            }
        default:
            setHeader("Authorization", value: "Bearer \(key.secret)", in: &headers)
        }
        return (url, headers)
    }

    private func setHeader(_ name: String, value: String, in headers: inout [String: String]) {
        for existing in headers.keys where existing.caseInsensitiveCompare(name) == .orderedSame {
            headers.removeValue(forKey: existing)
        }
        headers[name] = value
    }
}
