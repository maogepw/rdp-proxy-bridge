// Utilities/PortAllocator.swift
// 本地转发监听端口分配：在 [low,high] 范围内找空闲端口并预绑定。
import Foundation
import Darwin

struct PortAllocator {
    var range: ClosedRange<Int> = 19000...19999

    /// 返回一个可绑定的空闲端口；调用方负责用该端口 bind（O_EXCL 语义由 bind 本身保证）。
    func allocate() -> Int? {
        for port in range {
            if isFree(port) { return port }
        }
        return nil
    }

    static func isFree(port: Int) -> Bool {
        var a = PortAllocator()
        return a.isFree(port)
    }

    private func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }
}
