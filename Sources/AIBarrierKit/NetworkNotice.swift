import Foundation
import Darwin

public struct LsofConnection: Equatable {
    public var pid: pid_t
    public var remoteAddress: String

    public init(pid: pid_t, remoteAddress: String) {
        self.pid = pid
        self.remoteAddress = remoteAddress
    }

    /// Parse `lsof -nP -iTCP -sTCP:ESTABLISHED -Fpcn` records.
    public static func parse(_ text: String) -> [LsofConnection] {
        var pid: pid_t?
        var result: [LsofConnection] = []
        for line in text.split(whereSeparator: \ .isNewline).map(String.init) {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            if field == "p" { pid = pid_t(value) }
            guard field == "n", let pid, let arrow = value.range(of: "->") else { continue }
            let remote = String(value[arrow.upperBound...])
            let address: String
            if remote.hasPrefix("["), let close = remote.firstIndex(of: "]") {
                address = String(remote[remote.index(after: remote.startIndex)..<close])
            } else if let colon = remote.lastIndex(of: ":") {
                address = String(remote[..<colon])
            } else {
                address = remote
            }
            if !address.isEmpty { result.append(LsofConnection(pid: pid, remoteAddress: address)) }
        }
        return result
    }

    public static func snapshot(executable: String = "/usr/sbin/lsof",
                               arguments: [String] = ["-nP", "-iTCP", "-sTCP:ESTABLISHED", "-Fpcn"]) throws -> [LsofConnection] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // lsof exits 1 whenever it could not list *something* — routine for a non-root process
        // enumerating other accounts' sockets — while still printing valid records for everything
        // it could see. Only nothing-to-parse is a real failure; discarding a partial answer would
        // throw away every usable connection on every poll.
        if process.terminationStatus != 0 && data.isEmpty {
            throw BarrierError.message("lsof exited \(process.terminationStatus) with no output")
        }
        return parse(String(decoding: data, as: UTF8.self))
    }
}

public enum NetworkEndpointResolver {
    public static func resolve(_ hostname: String) throws -> Set<String> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        var head: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(hostname, nil, &hints, &head)
        guard status == 0 else {
            throw BarrierError.message("cannot resolve \(hostname): \(String(cString: gai_strerror(status)))")
        }
        defer { if let head { freeaddrinfo(head) } }
        var result = Set<String>()
        var cursor = head
        while let info = cursor?.pointee {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.ai_addr, info.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.insert(String(cString: buffer))
            }
            cursor = info.ai_next
        }
        return result
    }
}

/// Joins observed sockets to already-catalogued tool pids and emits notices. There is deliberately
/// no enforcement callback in this type: a Network Extension is the M8 boundary.
public final class NetworkNoticeMonitor {
    public let config: NetworkNoticeConfig
    public var connections: () throws -> [LsofConnection]
    public var resolve: (String) throws -> Set<String>
    /// How long a resolved endpoint address set is trusted. These hosts sit behind rotating anycast
    /// addresses, so a cache with no expiry goes quietly blind to real connections after a while.
    public var resolveTTL: TimeInterval = 300

    private let addresses = NSLock()
    private var resolved: [String: Set<String>] = [:]
    private var resolvedAt: Date?
    private var resolving = false
    private var resolveFailureReported = false
    private var pendingResolveFailure: Error?
    /// `getaddrinfo` blocks, and there are ~11 endpoints; doing that on the watcher's tick thread
    /// stalls offender detection behind a slow or unreachable resolver.
    private let resolver = DispatchQueue(label: "dev.ai-barrier.network-notice.resolve")
    private let resolverGroup = DispatchGroup()

    private var seen = Set<String>()
    private var lastPoll: Date?
    private var failureReported = false

    public init(config: NetworkNoticeConfig,
                connections: @escaping () throws -> [LsofConnection] = { try LsofConnection.snapshot() },
                resolve: @escaping (String) throws -> Set<String> = NetworkEndpointResolver.resolve) {
        self.config = config
        self.connections = connections
        self.resolve = resolve
    }

    /// Join the background resolution kicked off by `poll`. Tests use it so the asynchronous path
    /// is the one being exercised rather than a synchronous stand-in.
    public func waitForPendingResolution() { resolverGroup.wait() }

    private func takePendingResolveFailure() -> Error? {
        addresses.lock()
        defer { pendingResolveFailure = nil; addresses.unlock() }
        return pendingResolveFailure
    }

    /// The address table as it stands right now, refreshing it in the background when it is missing
    /// or older than `resolveTTL`. Never blocks: a poll before the first answer simply reports
    /// nothing, and the next poll sees the table.
    private func addressTable(at instant: Date) -> [String: Set<String>] {
        addresses.lock()
        let table = resolved
        let stale = resolvedAt.map { instant.timeIntervalSince($0) >= resolveTTL } ?? true
        let start = stale && !resolving
        if start { resolving = true }
        addresses.unlock()
        guard start else { return table }
        let endpoints = config.endpoints
        resolver.async(group: resolverGroup) { [weak self] in
            guard let self else { return }
            var next: [String: Set<String>] = [:]
            var failure: Error?
            for endpoint in endpoints {
                do { next[endpoint] = try self.resolve(endpoint) }
                catch { failure = error }
            }
            self.addresses.lock()
            // A failed lookup keeps its previous answer rather than dropping the endpoint: going
            // blind to an endpoint is the failure mode this monitor exists to avoid.
            for (endpoint, previous) in self.resolved where next[endpoint] == nil { next[endpoint] = previous }
            self.resolved = next
            // Stamped even when every lookup failed: otherwise an offline machine re-sweeps all
            // endpoints on every poll forever, because the table never stops looking stale.
            self.resolvedAt = instant
            self.resolving = false
            // `EventSink` is unsynchronized and the watcher's tick thread emits into it, so this
            // queue must never call it. Stash the failure; `poll` reports it on the tick thread.
            if let failure {
                if !self.resolveFailureReported {
                    self.resolveFailureReported = true
                    self.pendingResolveFailure = failure
                }
            } else {
                self.resolveFailureReported = false
            }
            self.addresses.unlock()
        }
        return table
    }

    public func poll(hits: [ToolMatcher.Hit], sink: EventSink, at instant: Date = Date()) {
        guard config.enabled else { return }
        if let lastPoll, instant.timeIntervalSince(lastPoll) < TimeInterval(config.pollIntervalSec) { return }
        lastPoll = instant
        if let failure = takePendingResolveFailure() {
            sink.emit(Event(kind: "network-notice-error", detail: "could not resolve every AI endpoint: \(failure); connections to it are not reported (nothing was blocked either way)"))
        }
        let hitByPid = Dictionary(hits.filter { $0.tool.mode != .off }.map { ($0.process.pid, $0) },
                                  uniquingKeysWith: { first, _ in first })
        // `lsof` is a subprocess on the watcher's tick thread and routinely takes hundreds of ms on
        // a busy machine. With no catalogued tool running its whole result would be discarded, so
        // never pay for it: the locked poll is what detects an offender.
        guard !hitByPid.isEmpty else { seen.removeAll(); failureReported = false; return }
        do {
            let sockets = try connections()
            let relevant = sockets.filter { hitByPid[$0.pid] != nil }
            guard !relevant.isEmpty else { seen.removeAll(); failureReported = false; return }
            let table = addressTable(at: instant)
            var current = Set<String>()
            for socket in relevant {
                guard let hit = hitByPid[socket.pid],
                      let endpoint = config.endpoints.first(where: { table[$0]?.contains(socket.remoteAddress) == true }) else { continue }
                let key = "\(hit.tool.id)|\(socket.pid)|\(endpoint)|\(socket.remoteAddress)"
                current.insert(key)
                if seen.insert(key).inserted {
                    sink.emit(Event(kind: "network-notice", tool: hit.tool.id, pid: socket.pid,
                                    detail: "outbound connection to \(endpoint) (\(socket.remoteAddress)); alert only — AI Barrier does not block network egress"),
                              banner: "\(hit.tool.name) connected to \(endpoint) — alert only")
                }
            }
            seen.formIntersection(current)
            failureReported = false
        } catch where !failureReported {
            failureReported = true
            sink.emit(Event(kind: "network-notice-error", detail: "network observation unavailable: \(error); no egress traffic was blocked"))
        } catch {}
    }
}
