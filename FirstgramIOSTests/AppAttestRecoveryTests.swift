import DeviceCheck
import XCTest
@testable import Firstgram

final class AppAttestRecoveryTests: XCTestCase {
    private actor Recorder {
        var attempts: [Bool] = []
        var active = 0
        var maximumActive = 0

        func record(_ replacement: Bool) { attempts.append(replacement) }
        func enter() {
            active += 1
            maximumActive = max(maximumActive, active)
        }
        func leave() { active -= 1 }
    }

    func testOnlyDeviceCheckInvalidInputAndInvalidKeyAreRecoverable() {
        for code in [DCError.Code.invalidInput, .invalidKey] {
            let error = NSError(domain: DCError.errorDomain, code: code.rawValue)
            XCTAssertTrue(AppAttestKeyFailure.classify(error) is AppAttestKeyFailure)
        }
        for code in [DCError.Code.serverUnavailable, .featureUnsupported, .unknownSystemFailure] {
            let error = NSError(domain: DCError.errorDomain, code: code.rawValue)
            XCTAssertFalse(AppAttestKeyFailure.classify(error) is AppAttestKeyFailure)
        }
        XCTAssertFalse(AppAttestKeyFailure.classify(URLError(.timedOut)) is AppAttestKeyFailure)
        XCTAssertFalse(AppAttestKeyFailure.classify(CancellationError()) is AppAttestKeyFailure)
        XCTAssertFalse(AppAttestKeyFailure.classify(NSError(domain: "server", code: 2)) is AppAttestKeyFailure)
    }

    func testWorkingKeyIsNotReplaced() async throws {
        let recorder = Recorder()
        let value = try await AppAttestRecoveryGate().run { replacement in
            await recorder.record(replacement)
            return 42
        }
        XCTAssertEqual(value, 42)
        let attempts = await recorder.attempts
        XCTAssertEqual(attempts, [false])
    }

    func testUnusableKeyGetsOneFreshRegistrationAttempt() async throws {
        let recorder = Recorder()
        let value = try await AppAttestRecoveryGate().run { replacement in
            await recorder.record(replacement)
            if !replacement { throw AppAttestKeyFailure(underlying: URLError(.unknown)) }
            return 42
        }
        XCTAssertEqual(value, 42)
        let attempts = await recorder.attempts
        XCTAssertEqual(attempts, [false, true])
    }

    func testPersistentFailureCannotLoopOrRotateOnEveryRefresh() async {
        let gate = AppAttestRecoveryGate()
        let recorder = Recorder()
        for _ in 0..<2 {
            do {
                let _: Int = try await gate.run { replacement in
                    await recorder.record(replacement)
                    throw AppAttestKeyFailure(underlying: URLError(.unknown))
                }
                XCTFail("An invalid proof must fail closed")
            } catch {}
        }
        let attempts = await recorder.attempts
        XCTAssertEqual(attempts, [false, true, false])
    }

    func testNetworkOrServerFailureDoesNotReplaceKey() async {
        let recorder = Recorder()
        do {
            let _: Int = try await AppAttestRecoveryGate().run { replacement in
                await recorder.record(replacement)
                throw URLError(.badServerResponse)
            }
            XCTFail("A server failure must propagate")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
        let attempts = await recorder.attempts
        XCTAssertEqual(attempts, [false])
    }

    func testCancellationPreventsRecovery() async {
        let recorder = Recorder()
        do {
            let _: Int = try await AppAttestRecoveryGate().run { replacement in
                await recorder.record(replacement)
                throw CancellationError()
            }
            XCTFail("Cancellation must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
        let attempts = await recorder.attempts
        XCTAssertEqual(attempts, [false])
    }

    func testConcurrentProofRequestsStaySerial() async throws {
        let gate = AppAttestRecoveryGate()
        let recorder = Recorder()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await gate.run { _ in
                        await recorder.enter()
                        try await Task.sleep(nanoseconds: 10_000_000)
                        await recorder.leave()
                        return 1
                    }
                }
            }
            for try await _ in group {}
        }
        let maximumActive = await recorder.maximumActive
        XCTAssertEqual(maximumActive, 1)
    }
}
