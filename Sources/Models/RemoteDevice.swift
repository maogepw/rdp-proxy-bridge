// Models/RemoteDevice.swift
import Foundation

struct RemoteDevice: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String          // 显示名称
    var host: String          // 目标地址
    var port: Int             // RDP 端口（默认 3389）
    var username: String?     // 可选
    var source: Source
    var proxyEnabled: Bool = false
    var proxyPort: Int?       // 分配到的本地代理端口
    
    enum Source: Codable, Hashable {
        case windowsApp
        case rdpFile(String)  // 文件路径
        case manual
    }
    
    var displayName: String {
        name.isEmpty ? "\(host):\(port)" : "\(name) (\(host):\(port))"
    }
    
    var rdpAddress: String {
        port == 3389 ? host : "\(host):\(port)"
    }
}
