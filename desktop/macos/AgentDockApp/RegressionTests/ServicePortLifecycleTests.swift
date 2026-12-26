import Darwin
import XCTest
@testable import WorkbenchKit

final class ServicePortLifecycleTests: XCTestCase {
    private func check(_ result: Int32) throws -> Int32 {
        guard result >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return result
    }

    func testRestartAfterServerClosesActiveConnection() throws {
        let server = try check(Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP))
        var serverOpen = true
        defer { if serverOpen { Darwin.close(server) } }
        var flag: Int32 = 1
        _ = try check(Darwin.setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &flag,
                                        socklen_t(MemoryLayout<Int32>.size)))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = try check(withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, size) }
        })
        _ = try check(Darwin.listen(server, 1))
        var length = size
        _ = try check(withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(server, $0, &length) }
        })
        let port = Int(UInt16(bigEndian: local.sin_port))
        XCTAssertFalse(ServiceController.canBindServicePort(host: "127.0.0.1", port: port))

        // 建立真实 TCP 连接，并让服务端先发送 FIN。等待两端都读到 EOF，避免依赖固定的 sleep。
        let client = try check(Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP))
        defer { Darwin.close(client) }
        _ = try check(withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, size) }
        })
        let accepted = try check(Darwin.accept(server, nil, nil))
        var acceptedOpen = true
        defer { if acceptedOpen { Darwin.close(accepted) } }
        for socket in [client, accepted] {
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            _ = try check(Darwin.setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                            socklen_t(MemoryLayout<timeval>.size)))
        }
        _ = try check(Darwin.shutdown(accepted, SHUT_WR))
        var byte: UInt8 = 0
        XCTAssertEqual(try check(Int32(Darwin.read(client, &byte, 1))), 0)
        _ = try check(Darwin.shutdown(client, SHUT_WR))
        XCTAssertEqual(try check(Int32(Darwin.read(accepted, &byte, 1))), 0)
        _ = try check(Darwin.close(accepted))
        acceptedOpen = false
        XCTAssertFalse(ServiceController.canBindServicePort(host: "127.0.0.1", port: port))
        _ = try check(Darwin.close(server))
        serverOpen = false

        // 用旧探针做对照，记录本机内核是否仍保留地址。
        let plain = try check(Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP))
        defer { Darwin.close(plain) }
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(plain, $0, size) }
        }
        let plainError = errno
        XCTAssertEqual(bound, -1, "Expected the old probe to reject a recently closed connection")
        XCTAssertEqual(plainError, EADDRINUSE)
        XCTAssertTrue(ServiceController.canBindServicePort(host: "127.0.0.1", port: port))
        XCTAssertFalse(ServiceController.canBindServicePort(host: "127.0.0.1", port: 0))
        XCTAssertFalse(ServiceController.canBindServicePort(host: "127.0.0.1", port: 65536))
    }
}
