//
//  AppRouterTests.swift
//  RoomLogTests
//
//  Created by Doyeon Kim on 10/6/26.
//

import Testing
import Foundation
@testable import RoomLog

/// 루트 전환 라우터 테스트.
/// 로그아웃 시 스캔 취소 요청 대기 상한이 지켜지지 않으면 서버가 늦을 때 토큰 삭제가 무한정 밀린다 (#204).
/// 자동 로그인이 계정을 기록하지 않으면 같은 계정의 수동 로그인이 자기 스캔 기록을 지운다 (#209).
@MainActor
@Suite(.timeLimit(.minutes(3)))
struct AppRouterTests {

    /// 자동 로그인은 마지막 계정을 기록만 하고 남은 스캔 상태는 정리하지 않는다
    @Test
    func 자동_로그인은_같은_계정으로_기록을_남긴다() throws {
        let suiteName = "AppRouterTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let lastLoginStore = LastLoginStore(userDefaults: defaults)
        let sut = AppRouter(container: DIContainer(), lastLoginStore: lastLoginStore)

        sut.completeAutoLogin(userId: 1)

        #expect(sut.state == .main)
        #expect(
            lastLoginStore.recordLogin(userId: 1) == false,
            "자동 로그인 뒤 같은 계정의 수동 로그인이 다른 계정으로 판정되면 안 됩니다"
        )
    }

    /// 세션 만료는 메인에서만 로그인으로 전환하고, 스캔 기록은 보존한다 (#232)
    @Test
    func 세션_만료는_로그인으로_전환하고_스캔_기록을_보존한다() throws {
        let suiteName = "AppRouterTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        let store = ScanArtifactStore(
            userDefaults: defaults,
            baseDirectory: tempDirectory,
            legacyDocumentsDirectory: tempDirectory.appendingPathComponent("Documents", isDirectory: true)
        )
        store.save(.polling(scanId: 7, houseId: 3))

        let manager = ScanProcessingManager(
            artifactStore: store,
            fileCache: MockUSDZFileCache(),
            backgroundContinuation: MockScanBackgroundContinuation(),
            completionNotifier: MockScanCompletionNotifier()
        )
        let container = DIContainer()
        container.register(ScanProcessingManager.self) { manager }
        let sut = AppRouter(container: container, lastLoginStore: LastLoginStore(userDefaults: defaults))
        sut.showMain()

        sut.handleSessionExpiration()

        #expect(sut.state == .login)
        #expect(store.restore() == .polling(scanId: 7, houseId: 3), "세션 만료가 스캔 기록을 지우면 안 됩니다")
    }

    /// 만료 직후 사라지는 화면이 매니저를 다시 꺼내도 새로 만들면 안 된다. 새 매니저는 토큰 없이 폴링을 재개해 기록을 지운다
    @Test
    func 세션_만료_후_매니저는_다시_로그인할_때만_새로_만든다() throws {
        let suiteName = "AppRouterTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let lastLoginStore = LastLoginStore(userDefaults: defaults)
        _ = lastLoginStore.recordLogin(userId: 1)

        let container = DIContainer()
        container.register(PathStore.self) { PathStore() }
        container.register(ScanProcessingManager.self) {
            ScanProcessingManager(
                fileCache: MockUSDZFileCache(),
                backgroundContinuation: MockScanBackgroundContinuation(),
                completionNotifier: MockScanCompletionNotifier()
            )
        }
        let sut = AppRouter(container: container, lastLoginStore: lastLoginStore)
        sut.showMain()
        let expiredManager = container.resolve(ScanProcessingManager.self)

        sut.handleSessionExpiration()
        #expect(container.resolve(ScanProcessingManager.self) === expiredManager)

        // 로그인 화면에서 완료 알림을 누른 경우
        container.resolve(PathStore.self).scanStatusRequest = 3
        sut.completeLogin(userId: 1)

        #expect(sut.state == .main)
        #expect(container.resolve(ScanProcessingManager.self) !== expiredManager)
        #expect(container.resolve(PathStore.self).scanStatusRequest == 3)
    }

    /// 메인이 아니면 세션 만료를 무시한다 — 빈 컨테이너의 resolve(fatalError)에 닿지 않아야 한다
    @Test
    func 세션_만료는_메인이_아니면_무시한다() {
        let sut = AppRouter(container: DIContainer())

        sut.handleSessionExpiration()
        #expect(sut.state == .splash)

        sut.showLogin()
        sut.handleSessionExpiration()
        #expect(sut.state == .login)
    }

    /// 타이머가 끝나면 원래 작업을 끝내거나 취소하지 않고 반환한다
    @Test
    func 대기_상한이_지나면_Task가_끝나지_않아도_반환한다() async {
        let (completion, release) = AsyncStream<Void>.makeStream()
        var taskFinished = false
        let pending = Task {
            for await _ in completion {}
            taskFinished = true
        }
        defer { release.finish() }

        await withTaskCancellationHandler {
            await confirmation("설정한 대기 상한으로 타이머를 시작한다") { timerStarted in
                await AppRouter.wait(for: pending, upTo: .milliseconds(200)) { duration in
                    #expect(duration == .milliseconds(200))
                    timerStarted()
                    // 실제 시간을 기다리지 않고 타이머 만료를 전달한다
                }
            }
        } onCancel: {
            // 회귀로 대기가 끝나지 않아도 전체 테스트 제한에 걸리면 작업을 정리한다
            release.finish()
        }

        #expect(taskFinished == false)
        #expect(pending.isCancelled == false)
        release.finish()
        await pending.value
    }

    /// Task가 먼저 끝나면 상한까지 기다리지 않는다
    @Test
    func Task가_먼저_끝나면_즉시_반환한다() async {
        let (completion, release) = AsyncStream<Void>.makeStream()
        let (timeout, releaseTimeout) = AsyncStream<Void>.makeStream()
        var taskFinished = false
        let pending = Task {
            for await _ in completion {}
            taskFinished = true
        }
        defer {
            release.finish()
            releaseTimeout.finish()
        }

        await withTaskCancellationHandler {
            await confirmation("타이머가 대기 중일 때 원래 작업이 끝난다") { timerStarted in
                await AppRouter.wait(for: pending, upTo: .seconds(10)) { duration in
                    #expect(duration == .seconds(10))
                    timerStarted()
                    release.finish()
                    for await _ in timeout {}
                    try Task.checkCancellation()
                    Issue.record("타이머 만료 전에 작업 완료만으로 반환해야 합니다")
                }
            }
        } onCancel: {
            release.finish()
            releaseTimeout.finish()
        }

        #expect(taskFinished)
        #expect(pending.isCancelled == false)
        await pending.value
    }
}
