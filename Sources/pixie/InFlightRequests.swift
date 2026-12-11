//
//  InFlightRequests.swift
//  pixie
//
//  Created by Eugene Sorokin on 11.12.2026.
//

import Foundation

/// Пауза перед отменой загрузки, у которой не осталось ожидающих.
///
/// За это время ячейка, ушедшая с экрана и сразу вернувшаяся,
/// снова находит ту же задачу. После `cancel()` ту же задачу
/// уже не оживить. У обобщённого типа нет статического хранимого
/// свойства, поэтому длительность объявлена рядом с актором.
private let abandonmentDelay: Duration = .milliseconds(50)

/// Реестр выполняющихся загрузок с общим результатом на один ключ.
///
/// Повторный вызов с тем же ключом ждёт уже запущенную задачу и свою
/// операцию не стартует. Отмена одного ожидающего не отменяет загрузку,
/// пока её ждёт кто-то ещё. Когда ожидающих не остаётся, задача
/// отменяется после короткой паузы: за это время тот же ключ может
/// присоединиться снова.
///
/// `operation` должно замечать отмену задачи. Иначе после `cancel()`
/// загрузка продолжается, а новый вызов с тем же ключом запускает
/// вторую. Ключ включает всё, от чего зависит результат: адрес,
/// размер и масштаб.
actor InFlightRequests<Key: Hashable & Sendable, Value: Sendable> {
    /// Одна загрузка и продолжения тех, кто её сейчас ждёт.
    ///
    /// Словарь продолжений живёт в одном экземпляре. Каждое
    /// продолжение резюмируется один раз, из `finish` или из `leave`.
    private final class Entry {
        /// Задача, результат которой получают ожидающие этой записи.
        let task: Task<Value, any Error>

        /// Продолжения вызовов, которые ещё не получили результат.
        ///
        /// Пустой словарь не разрешает немедленный `cancel()`: отмена
        /// откладывается на `abandonmentDelay`. К задаче с поднятым
        /// флагом отмены новые ожидающие не добавляются.
        var waiters: [UUID: CheckedContinuation<Value, any Error>] = [:]

        /// Создаёт запись для уже запущенной задачи.
        ///
        /// - Parameter task: Задача, результат которой получат
        ///   ожидающие этой записи.
        init(task: Task<Value, any Error>) {
            self.task = task
        }
    }

    /// Записи по ключу загрузки.
    ///
    /// Запись живёт, пока её задача не завершилась, в том числе после
    /// просьбы её отменить. Снимает запись `finish`, и только если
    /// в словаре всё ещё та же задача.
    private var entries: [Key: Entry] = [:]

    /// Возвращает результат общей загрузки для заданного ключа.
    ///
    /// Пока загрузка для `key` идёт и не отменена, вызов присоединяется
    /// к ней и свою `operation` не запускает. Отмена этого вызова
    /// снимает только его и сразу бросает ``CancellationError``.
    /// Общая задача отменяется, когда ожидающих не осталось и за
    /// `abandonmentDelay` никто не присоединился снова.
    ///
    /// - Parameters:
    ///   - key: Ключ загрузки. Включает всё, от чего зависит результат.
    ///   - operation: Работа первого ожидающего. Следующие вызовы
    ///     с тем же ключом её не запускают.
    /// - Returns: Результат общей загрузки.
    /// - Throws: ``CancellationError``, если отменён этот вызов,
    ///   в том числе если результат уже был готов. Ошибку `operation`,
    ///   если вызов дождался конца загрузки и она завершилась ошибкой.
    func value(
        for key: Key,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let waiter = UUID()

        do {
            let value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    enroll(
                        key: key,
                        waiter: waiter,
                        continuation: continuation,
                        operation: operation
                    )
                }
            } onCancel: {
                // onCancel синхронный и не изолирован на этом акторе.
                Task { await self.leave(key: key, waiter: waiter) }
            }

            // Завершение могло обогнать leave: значение уже отдано,
            // а вызов за это время отменили.
            try Task.checkCancellation()

            return value
        } catch {
            // Ошибка загрузки не уходит вызову, который уже отменён.
            try Task.checkCancellation()

            throw error
        }
    }

    /// Число загрузок, которые ещё не завершились.
    ///
    /// Сюда входит и загрузка, которую уже попросили отменить, если её
    /// задача ещё не закончилась. Свойство нужно тестам и метрикам.
    var count: Int { entries.count }

    /// Регистрирует ожидающего и при необходимости запускает загрузку.
    ///
    /// Выполняется синхронно на акторе, внутри
    /// `withCheckedThrowingContinuation`, до точки подвеса. Между
    /// проверкой словаря и вставкой нет `await`, поэтому два вызова
    /// не запускают две задачи на один ключ.
    ///
    /// Уже отменённый вызов получает ``CancellationError`` и в словарь
    /// не попадает: `onCancel` планирует `leave` раньше этой регистрации.
    ///
    /// - Parameters:
    ///   - key: Ключ загрузки.
    ///   - waiter: Идентификатор этого вызова.
    ///   - continuation: Продолжение, которое получит результат
    ///     или ``CancellationError``.
    ///   - operation: Работа, если загрузки для `key` ещё нет.
    private func enroll(
        key: Key,
        waiter: UUID,
        continuation: CheckedContinuation<Value, any Error>,
        operation: @escaping @Sendable () async throws -> Value
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())

            return
        }

        // Присоединяемся только к задаче без флага отмены: отменённая
        // завершится ошибкой, а cancel() уже не снять.
        if let entry = entries[key], !entry.task.isCancelled {
            entry.waiters[waiter] = continuation
            raisePriority(of: entry.task)

            return
        }

        let task = start(operation)
        let entry = Entry(task: task)

        entry.waiters[waiter] = continuation
        entries[key] = entry
        watch(key: key, task: task)
    }

    /// Запускает `operation` вне этого актора.
    ///
    /// - Parameter operation: Работа первого ожидающего.
    /// - Returns: Задача, которую будут ждать присоединившиеся вызовы.
    private nonisolated func start(
        _ operation: @escaping @Sendable () async throws -> Value
    ) -> Task<Value, any Error> {
        // Задача захватывает только operation и выполняется на общем
        // пуле, поэтому регистрация на этом акторе не ждёт загрузку.
        Task { try await operation() }
    }

    /// Ждёт завершения задачи и передаёт её результат на актор.
    ///
    /// Метод не изолирован актором, поэтому ожидание `result` не
    /// занимает его исполнитель. `self` нужен только для `finish`.
    ///
    /// - Parameters:
    ///   - key: Ключ записи, которую нужно снять.
    ///   - task: Задача, чьё завершение снимает запись. Более поздняя
    ///     задача с тем же ключом остаётся в словаре.
    private nonisolated func watch(key: Key, task: Task<Value, any Error>) {
        Task {
            let result = await task.result

            await self.finish(key: key, task: task, result: result)
        }
    }

    /// Поднимает приоритет идущей загрузки до приоритета этого вызова.
    ///
    /// Чтение `result` повышает приоритет задачи до приоритета текущего
    /// кода. Сам ожидающий ждёт своё продолжение и `result` не читает,
    /// поэтому повышение делает отдельная задача. Она ничего не
    /// сохраняет и заканчивается вместе с загрузкой.
    ///
    /// - Parameter task: Уже запущенная загрузка, к которой
    ///   присоединился этот вызов.
    private nonisolated func raisePriority(of task: Task<Value, any Error>) {
        Task { _ = await task.result }
    }

    /// Отдаёт результат ожидающим, которые ещё числятся за этой задачей.
    ///
    /// Запись снимается только при совпадении задачи: за время ожидания
    /// под тем же ключом могла начаться новая загрузка. Ожидающих,
    /// которых `leave` уже забрал, в словаре нет.
    ///
    /// - Parameters:
    ///   - key: Ключ завершившейся загрузки.
    ///   - task: Задача, которая завершилась. Совпадение с записью
    ///     в словаре разрешает её снять.
    ///   - result: Успех или ошибка `operation`, включая отмену самой задачи.
    private func finish(
        key: Key,
        task: Task<Value, any Error>,
        result: Result<Value, any Error>
    ) {
        guard let entry = entries[key], entry.task == task else { return }

        let waiters = entry.waiters

        // Снимаем запись до resume: возобновление может снова зайти
        // в актор и поставить на этот ключ новую задачу.
        entries[key] = nil

        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    /// Завершает вызов отменённого ожидающего через ``CancellationError``.
    ///
    /// Общая задача при этом не отменяется, пока её ждёт кто-то ещё.
    /// Пустая запись остаётся в словаре до `finish`.
    ///
    /// - Parameters:
    ///   - key: Ключ загрузки, которую ждал вызов.
    ///   - waiter: Идентификатор отменённого вызова. Повторный вызов
    ///     с тем же идентификатором ничего не делает.
    private func leave(key: Key, waiter: UUID) {
        guard
            let entry = entries[key],
            let continuation = entry.waiters.removeValue(forKey: waiter)
        else { return }

        if entry.waiters.isEmpty {
            // Запись остаётся до finish. cancel() необратим, а тот же
            // ключ может вернуться, пока флаг отмены ещё не поднят.
            scheduleAbandonment(key: key, task: entry.task)
        }

        continuation.resume(throwing: CancellationError())
    }

    /// Планирует отмену задачи, если за паузу к ней никто не вернётся.
    ///
    /// - Parameters:
    ///   - key: Ключ записи, у которой опустел словарь ожидающих.
    ///   - task: Задача этой записи. Если за паузу её сменила другая,
    ///     отмена не выполняется.
    private nonisolated func scheduleAbandonment(
        key: Key,
        task: Task<Value, any Error>
    ) {
        Task {
            try? await Task.sleep(for: abandonmentDelay)

            await self.cancelIfAbandoned(key: key, task: task)
        }
    }

    /// Отменяет задачу, если её по-прежнему никто не ждёт.
    ///
    /// Проверка и `cancel()` идут без `await`, поэтому новый ожидающий
    /// не может присоединиться между ними. Запись остаётся до `finish`.
    ///
    /// - Parameters:
    ///   - key: Ключ записи, которую проверяет метод.
    ///   - task: Задача, для которой планировалась отмена.
    private func cancelIfAbandoned(key: Key, task: Task<Value, any Error>) {
        guard
            let entry = entries[key],
            entry.task == task,
            entry.waiters.isEmpty
        else { return }

        entry.task.cancel()
    }
}
