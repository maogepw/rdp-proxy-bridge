// Models/ClashInfo.swift
import Foundation

struct ClashInfo {
    var httpPort: Int?       // HTTP 代理端口
    var socksPort: Int?      // SOCKS5 代理端口
    var mixedPort: Int?      // 混合端口
    var configPath: String?  // 配置文件路径
    var status: Status = .notRunning
    
    enum Status: String {
        case notRunning     // 未发现配置
        case configFound    // 配置存在但端口不可达
        case connected      // 代理可用（SOCKS 端口 TCP 可连）
    }
    
    /// 最佳可用代理端口（优先 socks > mixed > http）
    var bestPort: (port: Int, kind: ProxyKind)? {
        if let p = socksPort, status == .connected { return (p, .socks5) }
        if let p = mixedPort, status == .connected { return (p, .socks5) }
        if let p = httpPort, status == .connected { return (p, .http) }
        return nil
    }
    
    enum ProxyKind: String {
        case socks5
        case http
    }
}
