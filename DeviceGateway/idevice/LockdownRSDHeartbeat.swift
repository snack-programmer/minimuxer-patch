//
//  LockdownRSDHeartbeat.swift
//  IdeviceGateway
//
//  Keeps `com.apple.mobile.heartbeat` answering while an RSD tunnel built from
//  a classic Lockdown provider (CoreDeviceProxy -> adapter -> RSD) is in use.
//  Without this iOS closes the CoreDeviceProxy tunnel after a few seconds.
//

import Foundation
import IDevice
import DeviceGatewayAPI
import MinimuxerCommon

final class LockdownRSDHeartbeat: @unchecked Sendable {
    private static let heartbeatErrorCode: Int32 = 100
    private static let sleepyTimeSubCode: Int32 = 1

    private let client: OpaquePointer
    private let condition = NSCondition()
    private let label = "Lockdown RSD heartbeat"

    private var answeredCount = 0
    private var ended = false
    private var stopRequested = false

    /// Takes ownership of `client` (from `heartbeat_connect`) and begins
    /// answering Marco messages on a dedicated thread.
    init(client: OpaquePointer) {
        self.client = client
        let thread = Thread { [self] in
            run()
        }
        thread.name = "com.sidestore.lockdown-rsd-heartbeat"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    var isAnswering: Bool {
        condition.lock()
        defer { condition.unlock() }
        return answeredCount > 0 && !ended && !stopRequested
    }

    @discardableResult
    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while answeredCount == 0 && !ended && !stopRequested {
            if !condition.wait(until: deadline) { break }
        }
        return answeredCount > 0
    }

    /// Asks the heartbeat thread to stop. A blocked Marco read finishes on its
    /// timeout and then releases the FFI client.
    func stop() {
        condition.lock()
        stopRequested = true
        condition.broadcast()
        condition.unlock()
    }

    private var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopRequested
    }

    private func run() {
        var endReason = "the heartbeat connection ended unexpectedly"
        defer {
            heartbeat_client_free(client)
            condition.lock()
            ended = true
            let stopped = stopRequested
            condition.broadcast()
            condition.unlock()
            if stopped {
                verboseLog("[IdeviceGateway] \(label) stopped")
            } else {
                debugLog("[IdeviceGateway] \(label) ended: \(endReason)")
            }
        }

        var wait: UInt64 = 15

        while !isStopped {
            var interval: UInt64 = 0
            let marcoError = heartbeat_get_marco(client, wait, &interval)
            if let error = marcoError {
                let code = error.pointee.code
                let subCode = error.pointee.sub_code
                let message = error.pointee.message.map { String(cString: $0) } ?? "unknown error"
                idevice_error_free(error)

                if isStopped { return }

                if code == Self.heartbeatErrorCode {
                    if subCode == Self.sleepyTimeSubCode {
                        verboseLog("[IdeviceGateway] \(label): device is going to sleep; waiting for the next Marco.")
                    }
                    // HeartbeatTimeout and SleepyTime are not a closed
                    // connection. Keep answering; the next Marco may still come.
                    continue
                }

                endReason = "[\(code)/\(subCode)] \(message)"
                return
            }

            if isStopped { return }

            if let error = heartbeat_send_polo(client) {
                let code = error.pointee.code
                let subCode = error.pointee.sub_code
                let message = error.pointee.message.map { String(cString: $0) } ?? "unknown error"
                idevice_error_free(error)

                if isStopped { return }
                endReason = "sending Polo failed: [\(code)/\(subCode)] \(message)"
                return
            }

            wait = max(interval, 1) + 5

            condition.lock()
            answeredCount += 1
            let isFirst = answeredCount == 1
            condition.broadcast()
            condition.unlock()

            if isFirst {
                verboseLog("[IdeviceGateway] \(label) answered (device asks every \(interval) s).")
            }
        }
    }
}
