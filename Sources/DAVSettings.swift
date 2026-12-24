import Foundation
import Observation
import Security

@Observable @MainActor
final class DAVSettings {
    private let storageKey = "mangareader.webdav.sources"
    private let pinKey = "mangareader.webdav.pins"
    private let service = "MangaReader.WebDAV"
    private(set) var sources: [DAVSource] = []
    private(set) var pins: [RemoteRoute] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: storageKey) {
            sources = (try? JSONDecoder().decode([DAVSource].self, from: data)) ?? []
        }
        if let data = UserDefaults.standard.data(forKey: pinKey) {
            pins = (try? JSONDecoder().decode([RemoteRoute].self, from: data)) ?? []
        }
    }

    func password(_ source: DAVSource) -> String {
        var request = key(source)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func save(_ source: DAVSource, password: String) throws {
        let query = key(source)
        let value = Data(password.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw ComicError.remote("无法将密码保存到系统钥匙串。")
            }
        } else if status != errSecSuccess {
            throw ComicError.remote("无法更新系统钥匙串里的密码。")
        }
        if let index = sources.firstIndex(where: { $0.id == source.id }) {
            sources[index] = source
        } else {
            sources.append(source)
        }
        try persist()
    }

    func delete(_ source: DAVSource) throws {
        let status = SecItemDelete(key(source) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ComicError.remote("无法移除系统钥匙串里的密码。")
        }
        sources.removeAll { $0.id == source.id }
        pins.removeAll { $0.sourceID == source.id }
        try persist()
    }

    func isPinned(_ route: RemoteRoute) -> Bool {
        pins.contains { $0.sourceID == route.sourceID && $0.url == route.url }
    }

    func togglePinned(_ route: RemoteRoute) {
        if isPinned(route) {
            pins.removeAll { $0.sourceID == route.sourceID && $0.url == route.url }
        } else {
            pins.append(route)
        }
        try? persist()
    }

    private func persist() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(sources), forKey: storageKey)
        UserDefaults.standard.set(try JSONEncoder().encode(pins), forKey: pinKey)
    }

    private func key(_ source: DAVSource) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: source.id.uuidString]
    }
}
