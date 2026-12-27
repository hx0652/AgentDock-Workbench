import Foundation

// 每个连接仅服务于一轮握手。恢复网络时创建新连接，绝不重放旧的工具请求。
@MainActor
final class Connection {
    let socket: URLSessionWebSocketTask
    let files: NodeFiles
    let info: () -> Object
    let changed: (String) -> Void
    private var requests = [String: Task<Void, Never>]()
    private var heartbeat: Task<Void, Never>?
    private var stopped = false
    private var lastResponse = ContinuousClock.now
    private var failure: Error?
    private var pingTimeout: Task<Void,Never>?
    private var pingID = UUID()
    var hasPendingCalls: Bool { !requests.isEmpty }
    var isVerifying: Bool { pingTimeout != nil }

    // 应用从系统挂起中回来时，WebSocket 对象可能还在，但服务器已回收连接。
    func checkLiveness(confirmed: @escaping () -> Void = {}) {
        // 前台恢复和后台检查可能同时到达，不能重置已有的 8 秒超时。
        guard !stopped, !isVerifying else { return }
        let id = UUID()
        pingID = id
        pingTimeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(8)) } catch { return }
            guard let self, !self.stopped, self.pingID == id else { return }
            self.failure = URLError(.timedOut)
            self.stop()
        }
        socket.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, !self.stopped, self.pingID == id else { return }
                self.pingTimeout?.cancel()
                self.pingTimeout = nil
                if let error {
                    self.failure = error
                    self.stop()
                } else {
                    self.lastResponse = .now
                    confirmed()
                }
            }
        }
    }

    init(pairing: Pairing, files: NodeFiles, info: @escaping () -> Object, changed: @escaping (String) -> Void) throws {
        let endpoint = try Endpoint(pairing.origin)
        var request = URLRequest(url: try endpoint.socket())
        request.setValue("Bearer " + pairing.token, forHTTPHeaderField: "Authorization")
        socket = Transport.session.webSocketTask(with: request)
        socket.maximumMessageSize = 1024 * 1024
        self.files = files
        self.info = info
        self.changed = changed
    }

    func stop() {
        pingTimeout?.cancel()
        pingTimeout = nil
        files.revoke()
        stopped = true
        heartbeat?.cancel()
        heartbeat = nil
        for task in requests.values { task.cancel() }
        requests.removeAll()
        socket.cancel(with: .goingAway, reason: nil)
    }

    private func send(_ body: Object) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try await socket.send(.string(String(decoding: try encodeObject(body), as: UTF8.self)))
    }

    private func receive() async throws -> Object {
        switch try await socket.receive() {
        case let .data(data): return try decodeObject(data)
        case let .string(text): return try decodeObject(Data(text.utf8))
        @unknown default: throw DockError("未知的 WebSocket 消息")
        }
    }

    func run(device: String, ready: @escaping () -> Void) async throws {
        guard !stopped else { throw CancellationError() }
        defer { stop() }
        socket.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(18))
            self.failure = URLError(.timedOut)
            self.stop()
        }
        defer { timeout.cancel() }
        do {
            try await send(NodeProtocol.hello(device: device, writable: files.canWrite, enhanced: files.enhanced != nil))
            let frame = try await receive()
            timeout.cancel()
            guard frame["type"] as? String == "node.ready",
                  frame["protocol_version"] as? String == NodeProtocol.version,
                  let ms = frame["heartbeat_ms"] as? Int, (1000...120000).contains(ms) else {
                throw DockError("Nexus 节点协议或心跳参数不匹配")
            }
            guard !stopped else { throw CancellationError() }
            lastResponse = .now
            ready()
            heartbeat = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(ms))
                        if self.lastResponse.duration(to: .now) > .milliseconds(ms * 2 + 5000) {
                            throw URLError(.networkConnectionLost)
                        }
                        try await self.send(["type":"node.heartbeat"])
                    }
                } catch {
                    if !Task.isCancelled { self.failure = error; self.stop() }
                }
            }
            while !stopped {
                let msg = try await receive()
                if stopped { break }
                lastResponse = .now
                if msg["type"] as? String == "node.heartbeat" { continue }
                guard let id = msg["request_id"] as? String, !id.isEmpty, id.utf8.count <= 256 else {
                    throw DockError("节点消息缺少有效请求编号")
                }
                switch msg["type"] as? String {
                case "tool.cancel": requests[id]?.cancel()
                case "tool.invoke":
                    guard requests[id] == nil else { throw DockError("重复的请求编号") }
                    if requests.count >= 4 {
                        try await send(NodeProtocol.failure(id: id, message: "iPhone 正在处理其他请求"))
                        continue
                    }
                    requests[id] = Task { await self.answer(msg, id: id) }
                default: throw DockError("不支持的节点消息")
                }
            }
            if let failure { throw failure }
        } catch { throw failure ?? error }
    }

    private func answer(_ request: Object, id: String) async {
        defer { requests[id] = nil }
        let name = (request["arguments"] as? Object)?["tool"] as? String ?? "context.local"
        let snapshot = info()
        let worker = Task.detached(priority: .userInitiated) { [files] in
            try Task.checkCancellation()
            return try NodeProtocol.run(request, files: files, info: snapshot)
        }
        let result: Object
        do {
            let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                             onCancel: { worker.cancel() })
            result = try NodeProtocol.response(id: id, value: value)
        } catch {
            result = NodeProtocol.failure(id: id, message: error.localizedDescription)
        }
        guard !stopped, !Task.isCancelled else { return }
        do {
            try await send(result)
            let success = result["type"] as? String == "tool.result"
            if name == "ios_write_file" || name == "ios_apply_patch" {
                let path = ((request["arguments"] as? Object)?["arguments"] as? Object)?["path"] as? String
                changed((success ? "已写入并核对 · " : "写入未确认 · ") + String((path ?? "").prefix(140)))
            } else {
                changed(String(name.prefix(48)) + (success ? " · 已返回" : " · 已拒绝"))
            }
        } catch {
            if !Task.isCancelled { failure = error; stop() }
        }
    }
}
