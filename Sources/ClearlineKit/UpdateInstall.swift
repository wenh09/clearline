import Foundation

/// A single authorization is scoped to one copy of one package. Only UUIDs,
/// PIDs and a validated digest enter the command, never a user-provided path.
public struct UpdateInstall: Sendable {
    public let source: URL
    public let ready: URL
    public let command: String

    public init?(sha256: String, previousPID: Int32, agentPID: Int32 = getpid()) {
        guard previousPID > 1, agentPID > 1, agentPID != previousPID,
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let key = UUID().uuidString
        source = URL(fileURLWithPath: "/private/var/tmp/org.clearline.source." + key)
        ready = URL(fileURLWithPath: "/private/var/tmp/org.clearline.ready." + key)
        // The caller cannot write to the private copy. Never execute a script
        // supplied by the client. Installer checks its normal trust policy.
        command = """
        set -eu
        umask 077
        cd /
        src=\(source.path)
        ready=\(ready.path)
        private=$(/usr/bin/mktemp -d /private/var/tmp/org.clearline.install.XXXXXXXX)
        created=0
        trap '/bin/rm -f "$private/update.pkg"; /bin/rmdir "$private"; if [ "$created" = 1 ]; then /bin/rmdir "$ready"; fi' EXIT
        [ -d "$src" ] && [ ! -L "$src" ] && [ -f "$src/update.pkg" ] && [ ! -L "$src/update.pkg" ] || exit 1
        /bin/dd if="$src/update.pkg" of="$private/update.pkg" bs=1048576 count=257 2>/dev/null
        actual=$(/usr/bin/shasum -a 256 "$private/update.pkg")
        [ "${actual%% *}" = "\(sha256)" ] || exit 1
        kill -0 \(previousPID) || exit 1
        /bin/mkdir "$ready"
        created=1
        i=0
        while [ ! -f "$src/commit" ]; do
            [ -d "$src" ] && [ "$i" -lt 450 ] || exit 1
            kill -0 \(agentPID) || exit 1
            /bin/sleep 0.2
            i=$((i+1))
        done
        if kill -0 \(previousPID) 2>/dev/null; then exit 1; fi
        /usr/sbin/installer -pkg "$private/update.pkg" -target / >/dev/null
        """
    }

    public var authorized: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: ready.path) else { return false }
        return attrs[.type] as? FileAttributeType == .typeDirectory &&
            (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0
    }

    /// Standard Additions requests macOS authorization for this fixed command.
    /// No UI scripting, saved credentials or persistent privileged updater.
    public var authorizationSource: String {
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        set taskText to "\(literal)"
        set operation to "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME=/var/root /bin/sh -c " & quoted form of taskText
        do shell script operation with administrator privileges with prompt "去美国需要更新应用和网络组件。授权后将短暂断开并重新打开应用。"
        """
    }
}
