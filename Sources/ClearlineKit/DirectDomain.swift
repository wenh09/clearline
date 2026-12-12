import Foundation

public enum DirectDomain {
    public static func normalized(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host: String
        if value.hasPrefix("https://") || value.hasPrefix("http://") {
            guard let url = URLComponents(string: value), url.user == nil, url.password == nil,
                  let name = url.host, !name.contains("*") else { return nil }
            host = name
        } else { host = value }
        let base = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
        let labels = base.split(separator: ".", omittingEmptySubsequences: false)
        guard base.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }), labels.last?.contains(where: { $0.isLetter }) == true else { return nil }
        return host
    }

    public static func update(_ list: [String], input: String, remove: Bool) throws -> [String] {
        guard let domain = normalized(input) else { throw NetworkFailure.preferences("请输入完整域名、网址或 *.example.com 形式的子域规则。") }
        let filtered = list.filter { $0.lowercased() != domain }
        if remove {
            guard filtered.count < list.count else { throw NetworkFailure.preferences("列表中没有这条规则。") }
            return filtered
        }
        return filtered.count == list.count ? list + [domain] : list
    }
}
