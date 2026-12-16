//
//  NetworkClientTests.swift
//  RoomLogTests
//
//  Created by Doyeon Kim on 10/6/26.
//

import Testing
import Foundation
@testable import RoomLog

/// `NetworkClient`의 로그아웃·토큰 갱신 경합과 파일 업로드 경로 테스트.
/// 테스트 더블이 MainActor 격리라 스위트도 MainActor에서 돈다
@MainActor
struct NetworkClientTests {

    private let baseURL = URL(string: "https://\(UUID().uuidString).roomlog.test")!

    /// 로그아웃 중 갱신 응답이 늦게 도착하면 지운 토큰이 되살아난다 — 응답 후 취소 확인으로 막는다
    @Test
    func 로그아웃_뒤_도착한_갱신_응답은_토큰을_저장하지_않는다() async throws {
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService()
        let sut = NetworkClient(tokenStore: tokenStore, refreshService: refreshService)

        let refresh = Task { try await sut.forceRefreshToken() }
        await refreshService.waitUntilCalled()

        try await sut.logout()
        refreshService.release(TokenPair(accessToken: "new-at", refreshToken: "new-rt"))

        await #expect(throws: CancellationError.self) { try await refresh.value }
        #expect(tokenStore.savedPairs.isEmpty)
        #expect(await tokenStore.getAccessToken() == nil)
    }

    @Test
    func 로그아웃_없이_끝난_갱신은_토큰을_저장한다() async throws {
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService()
        let sut = NetworkClient(tokenStore: tokenStore, refreshService: refreshService)

        let refresh = Task { try await sut.forceRefreshToken() }
        await refreshService.waitUntilCalled()
        refreshService.release(TokenPair(accessToken: "new-at", refreshToken: "new-rt"))

        _ = try await refresh.value
        #expect(await tokenStore.getAccessToken() == "new-at")
        #expect(await tokenStore.getRefreshToken() == "new-rt")
    }

    /// 파일 업로드는 바디를 메모리에 올리지 않고 파일에서 보낸다. 401 재시도에서도 같은 파일이 다시 전송돼야 한다
    @Test
    func 파일_업로드는_파일_내용을_바디로_보내고_401_재시도에도_다시_보낸다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService(immediate: TokenPair(accessToken: "new-at", refreshToken: "new-rt"))
        let sut = NetworkClient(session: StubURLProtocol.makeSession(), tokenStore: tokenStore, refreshService: refreshService)

        let payload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        try payload.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        // 첫 응답은 401 → 갱신 → 재시도. 스텁은 호스트당 응답 하나라 두 번째도 401로 끝난다
        StubURLProtocol.register(host: host, statusCode: 401, body: Data())
        var request = URLRequest(url: baseURL.appending(path: "/upload"))
        request.httpMethod = "POST"

        await #expect(throws: NetworkError.self) {
            _ = try await sut.upload(request, fromFile: fileURL)
        }

        let requests = StubURLProtocol.requests(host: host)
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.body == payload })
        #expect(requests.map(\.authorization) == ["Bearer old-at", "Bearer new-at"])
    }

    /// 로그인처럼 토큰 없이 보낸 요청의 401은 자격 증명 거부다.
    /// 갱신으로 돌리면 refresh token이 없어 `unauthorized`로 바뀌고 서버가 보낸 에러 코드가 사라진다
    @Test(.bug("https://github.com/Hanium-Team404/roomlog-ios/issues/227"))
    func 인증_불필요_요청의_401은_갱신_없이_본문을_보존한다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: nil, refreshToken: nil)
        let refreshService = GatedRefreshService(immediate: TokenPair(accessToken: "new-at", refreshToken: "new-rt"))
        let sut = NetworkClient(session: StubURLProtocol.makeSession(), tokenStore: tokenStore, refreshService: refreshService)

        let body = Data(#"{"isSuccess":false,"error":{"code":"AUTH_001"}}"#.utf8)
        StubURLProtocol.register(host: host, statusCode: 401, body: body)
        var request = URLRequest(url: baseURL.appending(path: "/auth/login"))
        request.httpMethod = "POST"

        do {
            _ = try await sut.request(request)
            Issue.record("401 응답은 오류로 전달돼야 한다")
        } catch NetworkError.httpError(let statusCode, let data) {
            #expect(statusCode == 401)
            #expect(data == body, "서버 본문이 그대로 보존돼야 한다")
        } catch {
            Issue.record("예상과 다른 오류: \(error)")
        }

        let requests = StubURLProtocol.requests(host: host)
        #expect(requests.count == 1, "토큰 갱신 후 재시도가 없어야 한다")
        #expect(requests.first?.authorization == nil)
    }

    // MARK: - 세션 만료 (#232)

    /// 모든 호스트가 옛 토큰을 실은 첫 요청을 받을 때까지 기다린다. 끝나지 않으면 테스트의 timeLimit이 잡는다
    private func waitUntilSent(to hosts: [String]) async {
        while !Task.isCancelled, hosts.contains(where: { StubURLProtocol.requests(host: $0).isEmpty }) {
            await Task.yield()
        }
    }

    /// 동시에 401을 받은 요청들이 하나의 재발급을 공유하고 전부 새 토큰으로 재시도한다
    @Test(.timeLimit(.minutes(1)))
    func 동시_401_요청은_전부_새_토큰으로_재시도한다() async throws {
        let hostA = "\(UUID().uuidString).roomlog.test"
        let hostB = "\(UUID().uuidString).roomlog.test"
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService()
        let sut = NetworkClient(session: StubURLProtocol.makeSession(), tokenStore: tokenStore, refreshService: refreshService)

        StubURLProtocol.register(host: hostA, statusCode: 401, body: Data())
        StubURLProtocol.register(host: hostB, statusCode: 401, body: Data())

        let requestA = Task { try await sut.request(URLRequest(url: URL(string: "https://\(hostA)/a")!)) }
        let requestB = Task { try await sut.request(URLRequest(url: URL(string: "https://\(hostB)/b")!)) }
        await waitUntilSent(to: [hostA, hostB])
        refreshService.release(TokenPair(accessToken: "new-at", refreshToken: "new-rt"))

        // 스텁은 재시도에도 401을 돌려주므로 두 요청 다 unauthorized로 끝난다
        await #expect(throws: NetworkError.self) { _ = try await requestA.value }
        await #expect(throws: NetworkError.self) { _ = try await requestB.value }
        #expect(refreshService.refreshCallCount == 1)
        #expect(tokenStore.savedPairs.count == 1)
        #expect(StubURLProtocol.requests(host: hostA).map(\.authorization) == ["Bearer old-at", "Bearer new-at"])
        #expect(StubURLProtocol.requests(host: hostB).map(\.authorization) == ["Bearer old-at", "Bearer new-at"])
    }

    /// 401이 늦게 도착한 사이 다른 요청이 이미 갱신했다면 재발급 없이 새 토큰으로 재시도한다
    @Test
    func 이미_갱신된_뒤_도착한_401은_재발급하지_않는다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: "new-at", refreshToken: "new-rt", firstReadAccessToken: "old-at")
        let refreshService = GatedRefreshService(immediate: TokenPair(accessToken: "extra-at", refreshToken: "extra-rt"))
        let sut = NetworkClient(session: StubURLProtocol.makeSession(), tokenStore: tokenStore, refreshService: refreshService)

        StubURLProtocol.register(host: host, statusCode: 401, body: Data())

        await #expect(throws: NetworkError.self) {
            _ = try await sut.request(URLRequest(url: baseURL.appending(path: "/me")))
        }
        #expect(refreshService.refreshCallCount == 0)
        #expect(StubURLProtocol.requests(host: host).map(\.authorization) == ["Bearer old-at", "Bearer new-at"])
    }

    /// 이미 끝난 세션의 401이 늦게 도착해도 만료 처리를 반복하지 않는다. 그사이 저장된 새 로그인 토큰을 지울 수 있다
    @Test
    func 토큰이_지워진_뒤_도착한_401은_만료로_처리하지_않는다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: nil, refreshToken: nil, firstReadAccessToken: "old-at")
        let recorder = ExpirationRecorder()
        let sut = NetworkClient(
            session: StubURLProtocol.makeSession(),
            tokenStore: tokenStore,
            refreshService: GatedRefreshService(),
            onSessionExpired: { recorder.record() }
        )

        StubURLProtocol.register(host: host, statusCode: 401, body: Data())

        await #expect(throws: NetworkError.self) {
            _ = try await sut.request(URLRequest(url: baseURL.appending(path: "/me")))
        }
        #expect(StubURLProtocol.requests(host: host).map(\.authorization) == ["Bearer old-at"])
        #expect(tokenStore.clearCallCount == 0)
        #expect(recorder.count == 0)
    }

    /// 여러 요청이 함께 401을 받아도 재발급 거절 처리는 한 번만 일어난다
    @Test(.timeLimit(.minutes(1)))
    func 재발급_거절은_토큰을_지우고_만료를_한_번만_알린다() async throws {
        let hostA = "\(UUID().uuidString).roomlog.test"
        let hostB = "\(UUID().uuidString).roomlog.test"
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService()
        let recorder = ExpirationRecorder()
        let sut = NetworkClient(
            session: StubURLProtocol.makeSession(),
            tokenStore: tokenStore,
            refreshService: refreshService,
            onSessionExpired: { recorder.record() }
        )

        StubURLProtocol.register(host: hostA, statusCode: 401, body: Data())
        StubURLProtocol.register(host: hostB, statusCode: 401, body: Data())

        let requestA = Task { try await sut.request(URLRequest(url: URL(string: "https://\(hostA)/a")!)) }
        let requestB = Task { try await sut.request(URLRequest(url: URL(string: "https://\(hostB)/b")!)) }
        await waitUntilSent(to: [hostA, hostB])
        refreshService.reject(TokenRefreshError.serverError(statusCode: 401))

        await #expect(throws: NetworkError.self) { _ = try await requestA.value }
        await #expect(throws: NetworkError.self) { _ = try await requestB.value }
        #expect(refreshService.refreshCallCount == 1)
        #expect(tokenStore.clearCallCount == 1)
        #expect(recorder.count == 1)
        #expect(await tokenStore.getAccessToken() == nil)
        #expect(await tokenStore.getRefreshToken() == nil)
    }

    /// 스플래시의 세션 확인이 만료로 끝나도 같은 인스턴스로 로그인을 이어가므로, 그 뒤의 만료도 알려야 한다
    @Test
    func 만료_뒤_다시_로그인한_세션의_만료도_알린다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: nil, refreshToken: nil)
        let recorder = ExpirationRecorder()
        let sut = NetworkClient(
            session: StubURLProtocol.makeSession(),
            tokenStore: tokenStore,
            refreshService: GatedRefreshService(failure: TokenRefreshError.serverError(statusCode: 401)),
            onSessionExpired: { recorder.record() }
        )
        StubURLProtocol.register(host: host, statusCode: 401, body: Data())
        let request = URLRequest(url: baseURL.appending(path: "/me"))

        await #expect(throws: NetworkError.self) { _ = try await sut.request(request) }
        #expect(recorder.count == 1)

        try await tokenStore.save(accessToken: "login-at", refreshToken: "login-rt")
        await #expect(throws: NetworkError.self) { _ = try await sut.request(request) }

        #expect(recorder.count == 2)
        #expect(await tokenStore.getAccessToken() == nil)
        #expect(await tokenStore.getRefreshToken() == nil)
    }

    /// refresh token이 없으면 갱신 시도 없이 만료로 처리한다
    @Test
    func refresh_token이_없으면_만료로_처리한다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: nil)
        let refreshService = GatedRefreshService()
        let recorder = ExpirationRecorder()
        let sut = NetworkClient(
            session: StubURLProtocol.makeSession(),
            tokenStore: tokenStore,
            refreshService: refreshService,
            onSessionExpired: { recorder.record() }
        )

        StubURLProtocol.register(host: host, statusCode: 401, body: Data())

        await #expect(throws: NetworkError.self) {
            _ = try await sut.request(URLRequest(url: baseURL.appending(path: "/me")))
        }
        #expect(refreshService.refreshCallCount == 0)
        #expect(recorder.count == 1)
        #expect(await tokenStore.getAccessToken() == nil)
    }

    /// 전송 실패·403·서버 장애는 만료가 아니다 — 토큰을 유지하고 알림도 보내지 않는다
    @Test
    func 재발급이_401이_아닌_이유로_실패하면_토큰을_유지한다() async throws {
        let failures: [any Error] = [
            URLError(.notConnectedToInternet),
            URLError(.timedOut),
            TokenRefreshError.serverError(statusCode: 403),
            TokenRefreshError.serverError(statusCode: 500),
        ]
        for failure in failures {
            let host = "\(UUID().uuidString).roomlog.test"
            let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
            let recorder = ExpirationRecorder()
            let sut = NetworkClient(
                session: StubURLProtocol.makeSession(),
                tokenStore: tokenStore,
                refreshService: GatedRefreshService(failure: failure),
                onSessionExpired: { recorder.record() }
            )
            StubURLProtocol.register(host: host, statusCode: 401, body: Data())

            await #expect(throws: (any Error).self) {
                _ = try await sut.request(URLRequest(url: URL(string: "https://\(host)/me")!))
            }
            #expect(await tokenStore.getAccessToken() == "old-at", "\(failure)")
            #expect(await tokenStore.getRefreshToken() == "old-rt", "\(failure)")
            #expect(recorder.count == 0, "\(failure)")
        }
    }

    /// 재발급 성공 후 재시도가 또 401이어도 만료로 처리하지 않는다 — 갱신된 세션은 유효하고 해당 API 문제일 수 있다
    @Test
    func 재시도_401은_만료로_처리하지_않는다() async throws {
        let host = baseURL.host()!
        let tokenStore = InMemoryTokenStore(accessToken: "old-at", refreshToken: "old-rt")
        let refreshService = GatedRefreshService(immediate: TokenPair(accessToken: "new-at", refreshToken: "new-rt"))
        let recorder = ExpirationRecorder()
        let sut = NetworkClient(
            session: StubURLProtocol.makeSession(),
            tokenStore: tokenStore,
            refreshService: refreshService,
            onSessionExpired: { recorder.record() }
        )

        StubURLProtocol.register(host: host, statusCode: 401, body: Data())

        await #expect(throws: NetworkError.self) {
            _ = try await sut.request(URLRequest(url: baseURL.appending(path: "/me")))
        }
        #expect(recorder.count == 0)
        #expect(await tokenStore.getAccessToken() == "new-at")
        #expect(await tokenStore.getRefreshToken() == "new-rt")
    }
}

// MARK: - Test Doubles
// 프로토콜이 앱 타겟 기본 격리(MainActor)를 물려받아 actor로는 채택할 수 없다 — MainActor 클래스로 둔다

/// 메모리 토큰 저장소. 저장 호출을 기록한다
@MainActor
private final class InMemoryTokenStore: TokenStore {
    private var accessToken: String?
    private var refreshToken: String?
    private var firstReadAccessToken: String?
    private(set) var savedPairs: [(access: String, refresh: String)] = []
    private(set) var clearCallCount = 0

    /// `firstReadAccessToken`을 주면 첫 조회에만 그 값을 돌려줘 "보낸 뒤 토큰이 바뀐" 상황을 만든다
    init(accessToken: String?, refreshToken: String?, firstReadAccessToken: String? = nil) {
        self.firstReadAccessToken = firstReadAccessToken
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }

    func getAccessToken() async -> String? {
        defer { firstReadAccessToken = nil }
        return firstReadAccessToken ?? accessToken
    }
    func getRefreshToken() async -> String? { refreshToken }

    func save(accessToken: String, refreshToken: String) async throws {
        savedPairs.append((accessToken, refreshToken))
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }

    func clear() async throws {
        clearCallCount += 1
        accessToken = nil
        refreshToken = nil
    }
}

/// `release`가 호출될 때까지 `refresh`를 붙잡아 두는 갱신 서비스. 취소돼도 깨어나지 않아 "늦게 도착한 응답"을 흉내 낸다
@MainActor
private final class GatedRefreshService: TokenRefreshService {
    private let immediate: TokenPair?
    private let failure: (any Error)?
    private var outcome: Result<TokenPair, any Error>?
    private var pending: [CheckedContinuation<TokenPair, any Error>] = []
    private var calledWaiters: [CheckedContinuation<Void, Never>] = []
    private var isCalled = false
    private(set) var refreshCallCount = 0

    /// `immediate`를 주면 붙잡지 않고 바로 돌려주고, `failure`를 주면 바로 던진다
    init(immediate: TokenPair? = nil, failure: (any Error)? = nil) {
        self.immediate = immediate
        self.failure = failure
    }

    func refresh(_ refreshToken: String) async throws -> TokenPair {
        refreshCallCount += 1
        if let failure { throw failure }
        if let immediate { return immediate }
        // 결과가 정해진 뒤에 도착한 호출은 붙잡으면 깨울 방법이 없으므로 바로 돌려준다
        if let outcome { return try outcome.get() }
        isCalled = true
        calledWaiters.forEach { $0.resume() }
        calledWaiters.removeAll()
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }

    func waitUntilCalled() async {
        if isCalled { return }
        await withCheckedContinuation { calledWaiters.append($0) }
    }

    func release(_ tokenPair: TokenPair) {
        finish(.success(tokenPair))
    }

    func reject(_ error: any Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<TokenPair, any Error>) {
        outcome = result
        pending.forEach { $0.resume(with: result) }
        pending.removeAll()
    }
}

/// 세션 만료 알림 횟수 기록
@MainActor
private final class ExpirationRecorder {
    private(set) var count = 0
    func record() { count += 1 }
}
