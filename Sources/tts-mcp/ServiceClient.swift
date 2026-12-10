import AgentHooks
import Darwin
import Foundation

/// One request to the daemon. If the daemon is restarting or not loaded, starts it and retries.
/// `patience` bounds the wait for the connection and again for the reply; the daemon replies as
/// soon as the alert is queued.
enum ServiceClient {
    static func send(_ request: ServiceRequest, patience: Int = 5) throws -> ServiceReply {
        try exchange(try connect(patience: TimeInterval(patience)), request, patience: patience)
    }

    /// Sends only to a daemon that is listening already, and returns nil when none is: for requests
    /// that have nothing to do without one, such as an interrupt.
    static func sendIfRunning(_ request: ServiceRequest, patience: Int) throws -> ServiceReply? {
        guard let descriptor = try? LocalSocket.connect(to: ServiceConfiguration.socketPath) else { return nil }
        return try exchange(descriptor, request, patience: patience)
    }

    private static func exchange(_ descriptor: Int32, _ request: ServiceRequest, patience: Int) throws -> ServiceReply {
        defer { close(descriptor) }
        var request = request
        let reportsPrompt = request.command == .interrupt || request.command == .cancelHeld
        if !reportsPrompt, request.focusActive == nil { request.focusActive = FocusState.isActive() }
        LocalSocket.setTimeout(descriptor, seconds: patience)
        try LocalSocket.writeLine(descriptor, try JSONEncoder().encode(request))
        return try JSONDecoder().decode(ServiceReply.self, from: try LocalSocket.readLine(descriptor))
    }

    private static func connect(patience: TimeInterval) throws -> Int32 {
        if let descriptor = try? LocalSocket.connect(to: ServiceConfiguration.socketPath) { return descriptor }
        startAgent()
        let deadline = Date().addingTimeInterval(patience)
        while true {
            do {
                return try LocalSocket.connect(to: ServiceConfiguration.socketPath)
            } catch where Date() < deadline {
                usleep(25_000)
            }
        }
    }

    private static func startAgent() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "gui/\(getuid())/\(ServiceConfiguration.agentLabel)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil { process.waitUntilExit() }
    }
}
