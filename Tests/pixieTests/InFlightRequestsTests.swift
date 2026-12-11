import Foundation
import Testing
@testable import pixie

// Пауза в InFlightRequests — 50 мс. 15 мс застаёт задачу ещё живой,
// 120 мс даёт cancel() сработать с запасом на планировщик.
private let insideAbandonmentDelay: Duration = .milliseconds(15)
private let afterAbandonmentDelay: Duration = .milliseconds(120)
private let minimumObservedCancellation: Duration = .milliseconds(30)

private struct ProbeError: Error, Equatable {}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func step() {
        lock.lock()
        count += 1
        let current = count
        let ready = waiters.filter { current >= $0.0 }
        waiters.removeAll { current >= $0.0 }
        lock.unlock()
        for (_, continuation) in ready {
            continuation.resume()
        }
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func wait(until expected: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if count >= expected {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((expected, continuation))
                lock.unlock()
            }
        }
    }
}

private final class DurationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Duration?

    func set(_ value: Duration) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Duration? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    func raise() {
        lock.lock()
        stored = true
        lock.unlock()
    }

    var isRaised: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private func makeRequests() -> InFlightRequests<String, Int> {
    InFlightRequests()
}

private func expectCancellation<T: Sendable>(_ task: Task<T, any Error>) async {
    let result = await task.result
    #expect(throws: CancellationError.self) {
        try result.get()
    }
}

private func expectValueOrCancellation(_ result: Result<Int, any Error>) {
    switch result {
    case .success(1):
        break
    case .failure(is CancellationError):
        break
    case .success(let value):
        Issue.record("Неожиданное значение \(value)")
    case .failure(let error):
        Issue.record("Неожиданная ошибка \(error)")
    }
}

private func waitUntilCount(
    _ requests: InFlightRequests<String, Int>,
    equals expected: Int
) async {
    for _ in 0..<100 {
        if await requests.count == expected {
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    let count = await requests.count
    #expect(count == expected)
}

@Suite("Слияние")
struct CoalescingTests {
    @Test("Один вызов возвращает значение и обнуляет счётчик")
    func singleCallReturnsValueAndClearsCount() async throws {
        let requests = makeRequests()
        let countBefore = await requests.count
        #expect(countBefore == 0)

        let value = try await requests.value(for: "k") { 7 }

        let countAfter = await requests.count
        #expect(value == 7)
        #expect(countAfter == 0)
    }

    @Test("Повторный вызов после успеха запускает операцию снова")
    func secondCallAfterSuccessStartsAgain() async throws {
        let requests = makeRequests()
        let runs = Counter()

        let first = try await requests.value(for: "k") {
            runs.step()
            return 1
        }
        let second = try await requests.value(for: "k") {
            runs.step()
            return 2
        }

        #expect(first == 1)
        #expect(second == 2)
        #expect(runs.value == 2)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("Два одновременных вызова делят одну операцию")
    func concurrentCallersShareOneOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 5
            }
        }
        await started.wait(until: 1)

        let second = Task {
            try await requests.value(for: "k") {
                extraRuns.step()
                return 9
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        let count = await requests.count
        #expect(count == 1)
        #expect(extraRuns.value == 0)

        await gate.open()
        let firstValue = try await first.value
        let secondValue = try await second.value
        #expect(firstValue == 5)
        #expect(secondValue == 5)
        #expect(extraRuns.value == 0)
    }

    @Test("Три ожидающих получают результат одной операции")
    func threeCallersShareOneOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 4
            }
        }
        await started.wait(until: 1)

        let rest = (0..<2).map { _ in
            Task {
                try await requests.value(for: "k") {
                    extraRuns.step()
                    return 0
                }
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        let count = await requests.count
        #expect(count == 1)
        #expect(extraRuns.value == 0)

        await gate.open()
        #expect(try await first.value == 4)
        for task in rest {
            #expect(try await task.value == 4)
        }
        #expect(extraRuns.value == 0)
    }

    @Test("Разные ключи запускают разные операции")
    func distinctKeysRunSeparately() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gateA = Gate()
        let gateB = Gate()
        let first = Task {
            try await requests.value(for: "a") {
                started.step()
                await gateA.wait()
                return 1
            }
        }
        let second = Task {
            try await requests.value(for: "b") {
                started.step()
                await gateB.wait()
                return 2
            }
        }
        await started.wait(until: 2)
        let count = await requests.count
        #expect(count == 2)

        await gateA.open()
        await gateB.open()
        #expect(try await first.value == 1)
        #expect(try await second.value == 2)
        #expect(started.value == 2)
    }
}

@Suite("Ошибка операции")
struct OperationErrorTests {
    @Test("Ошибка возвращается вызывающему, следующий вызов стартует заново")
    func operationErrorIsReturnedAndThenRetried() async throws {
        let requests = makeRequests()
        let runs = Counter()

        await #expect(throws: ProbeError.self) {
            try await requests.value(for: "k") {
                runs.step()
                throw ProbeError()
            }
        }
        let value = try await requests.value(for: "k") {
            runs.step()
            return 3
        }

        #expect(value == 3)
        #expect(runs.value == 2)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("Два ожидающих получают одну и ту же ошибку")
    func twoWaitersShareTheSameError() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                throw ProbeError()
            }
        }
        await started.wait(until: 1)
        let second = Task {
            try await requests.value(for: "k") {
                extraRuns.step()
                return 1
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        #expect(extraRuns.value == 0)

        await gate.open()
        await #expect(throws: ProbeError.self) { try await first.value }
        await #expect(throws: ProbeError.self) { try await second.value }
        #expect(started.value == 1)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("CancellationError операции доходит до тех, кто сам не отменялся")
    func operationCancellationReachesActiveWaiters() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                throw CancellationError()
            }
        }
        await started.wait(until: 1)
        let second = Task {
            try await requests.value(for: "k") {
                extraRuns.step()
                return 2
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)

        await gate.open()
        await expectCancellation(first)
        await expectCancellation(second)
        #expect(extraRuns.value == 0)

        let value = try await requests.value(for: "k") {
            started.step()
            return 3
        }
        #expect(value == 3)
        #expect(started.value == 2)
    }
}

@Suite("Отмена вызывающего", .serialized)
struct CallerCancellationTests {
    @Test("Единственный ожидающий выходит до конца операции")
    func cancellingTheOnlyWaiterReturnsBeforeTheOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let task = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 1
            }
        }
        await started.wait(until: 1)

        task.cancel()
        await expectCancellation(task)
        let countWhileBlocked = await requests.count
        #expect(countWhileBlocked == 1)

        await gate.open()
        await waitUntilCount(requests, equals: 0)
    }

    @Test("Отмена одного из двух оставляет второму значение")
    func cancellingOneWaiterLeavesTheOtherWithTheValue() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 1
            }
        }
        await started.wait(until: 1)
        let second = Task {
            try await requests.value(for: "k") {
                extraRuns.step()
                return 2
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)

        first.cancel()
        await expectCancellation(first)
        #expect(extraRuns.value == 0)

        await gate.open()
        #expect(try await second.value == 1)
        #expect(started.value == 1)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("Отмена одного из двух оставляет второму ошибку операции")
    func cancellingOneWaiterLeavesTheOtherWithTheError() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                throw ProbeError()
            }
        }
        await started.wait(until: 1)
        let second = Task {
            try await requests.value(for: "k") {
                return 2
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)

        first.cancel()
        await expectCancellation(first)
        await gate.open()
        await #expect(throws: ProbeError.self) { try await second.value }
    }

    @Test("Отмена всех ожидающих не отменяет операцию внутри паузы")
    func cancellingEveryWaiterKeepsTheOperationThroughTheDelay() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let sawCancellation = Flag()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                if Task.isCancelled {
                    sawCancellation.raise()
                }
                return 1
            }
        }
        await started.wait(until: 1)
        let second = Task {
            try await requests.value(for: "k") {
                return 2
            }
        }
        try await Task.sleep(for: insideAbandonmentDelay)

        first.cancel()
        second.cancel()
        await expectCancellation(first)
        await expectCancellation(second)

        try await Task.sleep(for: insideAbandonmentDelay)
        await gate.open()
        await waitUntilCount(requests, equals: 0)
        #expect(sawCancellation.isRaised == false)
        #expect(started.value == 1)
    }

    @Test("Отмена одного ключа не трогает загрузку другого")
    func cancellingOneKeyLeavesTheOtherRunning() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gateA = Gate()
        let gateB = Gate()
        let first = Task {
            try await requests.value(for: "a") {
                started.step()
                await gateA.wait()
                return 1
            }
        }
        let second = Task {
            try await requests.value(for: "b") {
                started.step()
                await gateB.wait()
                return 2
            }
        }
        await started.wait(until: 2)

        first.cancel()
        await expectCancellation(first)
        let count = await requests.count
        #expect(count == 2)

        await gateB.open()
        #expect(try await second.value == 2)
        await gateA.open()
        await waitUntilCount(requests, equals: 0)
    }

    @Test("Уже отменённый вызов не запускает операцию")
    func alreadyCancelledCallDoesNotStartOperation() async throws {
        let requests = makeRequests()
        let entered = Counter()
        let runs = Counter()
        let task = Task {
            entered.step()
            while !Task.isCancelled {
                await Task.yield()
            }
            return try await requests.value(for: "k") {
                runs.step()
                return 1
            }
        }
        await entered.wait(until: 1)

        task.cancel()
        await expectCancellation(task)
        #expect(runs.value == 0)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("Гонка завершения и отмены завершает вызов ровно один раз")
    func completionRacesCancellationExactlyOnce() async {
        for _ in 0..<20 {
            let requests = makeRequests()
            let gate = Gate()
            let task = Task {
                try await requests.value(for: "k") {
                    await gate.wait()
                    return 1
                }
            }
            async let opened: Void = gate.open()
            task.cancel()
            await opened

            expectValueOrCancellation(await task.result)
            await waitUntilCount(requests, equals: 0)
        }
    }
}

@Suite("Пауза перед отменой", .serialized)
struct AbandonmentDelayTests {
    @Test("Единственный ожидающий отменяет операцию только после паузы")
    func soleWaiterCancelWaitsOutTheDelay() async throws {
        let requests = makeRequests()
        let started = Counter()
        let elapsed = DurationBox()
        let clock = ContinuousClock()
        let task = Task {
            try await requests.value(for: "k") {
                started.step()
                let start = clock.now
                for _ in 0..<80 {
                    do {
                        try await Task.sleep(for: .milliseconds(5))
                    } catch is CancellationError {
                        elapsed.set(clock.now - start)
                        return 0
                    }
                }
                return 0
            }
        }
        await started.wait(until: 1)
        task.cancel()
        await expectCancellation(task)

        try await Task.sleep(for: insideAbandonmentDelay)
        let countDuringDelay = await requests.count
        let elapsedDuringDelay = elapsed.value
        #expect(countDuringDelay == 1)
        #expect(elapsedDuringDelay == nil)

        await waitUntilCount(requests, equals: 0)
        let observed = elapsed.value
        #expect(observed != nil)
        if let observed {
            #expect(observed >= minimumObservedCancellation)
        }
    }

    @Test("Повторный вызов внутри паузы делит ту же операцию")
    func rejoinDuringTheDelaySharesTheOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let joined = Flag()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 1
            }
        }
        await started.wait(until: 1)
        first.cancel()
        await expectCancellation(first)

        try await Task.sleep(for: insideAbandonmentDelay)
        let second = Task {
            let value = try await requests.value(for: "k") {
                extraRuns.step()
                return 2
            }
            joined.raise()
            return value
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        #expect(joined.isRaised == false)
        #expect(extraRuns.value == 0)

        await gate.open()
        #expect(try await second.value == 1)
        #expect(started.value == 1)
    }

    @Test("Успех внутри паузы никому не отдаётся, следующий вызов стартует заново")
    func successDuringTheDelayIsDiscarded() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                return 1
            }
        }
        await started.wait(until: 1)
        first.cancel()
        await expectCancellation(first)

        await gate.open()
        await waitUntilCount(requests, equals: 0)
        let value = try await requests.value(for: "k") {
            started.step()
            return 2
        }

        #expect(value == 2)
        #expect(started.value == 2)
    }

    @Test("Ошибка внутри паузы не залипает на следующем вызове")
    func errorDuringTheDelayIsDiscarded() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                throw ProbeError()
            }
        }
        await started.wait(until: 1)
        first.cancel()
        await expectCancellation(first)

        await gate.open()
        await waitUntilCount(requests, equals: 0)
        let value = try await requests.value(for: "k") {
            started.step()
            return 2
        }

        #expect(value == 2)
        #expect(started.value == 2)
    }

    @Test("Повторный уход и приход отменяют одну операцию один раз")
    func leaveAndRejoinStillCancelsOnceAfterTheDelay() async throws {
        let requests = makeRequests()
        let started = Counter()
        let extraRuns = Counter()
        let joined = Flag()
        let task = Task {
            try await requests.value(for: "k") {
                started.step()
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(5))
                }
                return 1
            }
        }
        await started.wait(until: 1)
        task.cancel()
        await expectCancellation(task)

        try await Task.sleep(for: insideAbandonmentDelay)
        let second = Task {
            let value = try await requests.value(for: "k") {
                extraRuns.step()
                return 2
            }
            joined.raise()
            return value
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        #expect(joined.isRaised == false)
        #expect(extraRuns.value == 0)

        second.cancel()
        await expectCancellation(second)
        await waitUntilCount(requests, equals: 0)
        #expect(started.value == 1)
        #expect(extraRuns.value == 0)
    }
}

@Suite("Следующее поколение", .serialized)
struct NextGenerationTests {
    @Test("Вызов после cancel() запускает вторую операцию")
    func joinAfterCancelStartsASecondOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await gate.wait()
                try Task.checkCancellation()
                return 1
            }
        }
        await started.wait(until: 1)
        first.cancel()
        await expectCancellation(first)

        try await Task.sleep(for: afterAbandonmentDelay)
        let second = try await requests.value(for: "k") {
            started.step()
            return 2
        }
        let countWhileFirstStillBlocked = await requests.count
        #expect(second == 2)
        #expect(started.value == 2)
        #expect(countWhileFirstStillBlocked == 0)

        await gate.open()
        await waitUntilCount(requests, equals: 0)
        #expect(started.value == 2)
    }

    @Test("Просроченная пауза не отменяет следующую операцию")
    func expiredDelayDoesNotCancelTheNextOperation() async throws {
        let requests = makeRequests()
        let started = Counter()
        let firstGate = Gate()
        let secondGate = Gate()
        let first = Task {
            try await requests.value(for: "k") {
                started.step()
                await firstGate.wait()
                return 1
            }
        }
        await started.wait(until: 1)
        first.cancel()
        await expectCancellation(first)

        await firstGate.open()
        await waitUntilCount(requests, equals: 0)

        let second = Task {
            try await requests.value(for: "k") {
                started.step()
                await secondGate.wait()
                try Task.checkCancellation()
                return 2
            }
        }
        await started.wait(until: 2)
        try await Task.sleep(for: afterAbandonmentDelay)
        let count = await requests.count
        #expect(count == 1)

        await secondGate.open()
        #expect(try await second.value == 2)
        #expect(started.value == 2)
    }
}

@Suite("Повторный вход")
struct ReentryTests {
    @Test("Операция может дождаться другого ключа")
    func operationMayCallValueForAnotherKey() async throws {
        let requests = makeRequests()
        let runs = Counter()

        let value = try await requests.value(for: "a") {
            runs.step()
            return try await requests.value(for: "b") {
                runs.step()
                return 2
            }
        }

        #expect(value == 2)
        #expect(runs.value == 2)
        let count = await requests.count
        #expect(count == 0)
    }

    @Test("Повторный вход с тем же ключом не завершается")
    func operationCallingValueForTheSameKeyDoesNotFinish() async throws {
        let requests = makeRequests()
        let finished = Flag()
        let call = Task {
            do {
                _ = try await requests.value(for: "k") {
                    // Внутренний вызов ждёт ту же задачу, что и operation.
                    try await requests.value(for: "k") { 1 }
                }
            } catch {
                finished.raise()
                return
            }
            finished.raise()
        }

        try await Task.sleep(for: .milliseconds(300))
        #expect(finished.isRaised == false)
        call.cancel()
    }
}

@Suite("Счётчик")
struct InFlightCountTests {
    @Test("Счётчик считает загрузки, а не ожидающих")
    func countTracksFlightsRatherThanWaiters() async throws {
        let requests = makeRequests()
        let started = Counter()
        let gateA = Gate()
        let gateB = Gate()
        let empty = await requests.count
        #expect(empty == 0)

        let first = Task {
            try await requests.value(for: "a") {
                started.step()
                await gateA.wait()
                return 1
            }
        }
        await started.wait(until: 1)
        let oneFlight = await requests.count
        #expect(oneFlight == 1)

        let second = Task {
            try await requests.value(for: "a") { 2 }
        }
        try await Task.sleep(for: insideAbandonmentDelay)
        let stillOneFlight = await requests.count
        #expect(stillOneFlight == 1)

        let other = Task {
            try await requests.value(for: "b") {
                started.step()
                await gateB.wait()
                return 3
            }
        }
        await started.wait(until: 2)
        let twoFlights = await requests.count
        #expect(twoFlights == 2)

        first.cancel()
        await expectCancellation(first)
        let countAfterCancel = await requests.count
        #expect(countAfterCancel == 2)

        await gateA.open()
        #expect(try await second.value == 1)
        let countAfterFirstFlight = await requests.count
        #expect(countAfterFirstFlight == 1)

        await gateB.open()
        #expect(try await other.value == 3)
        let countAtRest = await requests.count
        #expect(countAtRest == 0)
    }
}
