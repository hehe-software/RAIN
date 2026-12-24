// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation
import Security

/// What the kernel says about the other end of an agent socket and the program that
/// started it (mac-agent-bridge D4). From inside the App Sandbox the launcher's code
/// signature can't be read, so this is all Rain can know for sure.
struct AgentPeer: Equatable, Sendable {
    let pid: Int32
    let uid: UInt32
    /// The client is Apple's own `/usr/bin/nc`, checked by its audit token.
    let clientIsAppleNC: Bool
    let parentPID: Int32
    let parentUID: UInt32
    let parentPath: String
    /// Microseconds since 1970.
    let parentStarted: UInt64

    var parentName: String { (parentPath as NSString).lastPathComponent }
}

enum AgentIdentity {
    /// Programs that run whatever they are given: never remembered as an agent's launcher.
    static let neverLaunchers: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "env", "login", "sudo", "su",
        "node", "bun", "deno", "python", "python3", "ruby", "perl", "php", "osascript", "nc", "launchd",
        "tmux", "screen", "Terminal", "iTerm2", "Ghostty", "ghostty", "Warp", "kitty", "alacritty", "wezterm",
        "Code", "Code Helper", "Cursor", "Xcode", "vim", "nvim", "emacs", "make", "xargs",
    ]

    /// Reads the peer of an accepted agent socket: its uid, whether it is Apple's `nc`, and
    /// its direct parent's path and start time, read twice so a pid reused in between shows.
    static func examine(socket fd: Int32) -> AgentPeer? {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        var token = audit_token_t()
        size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return nil }
        let isNC = isAppleNC(token)
        guard let first = process(pid), let parent = process(first.parent), let path = executablePath(first.parent),
              let again = process(pid), again.parent == first.parent,
              let parentAgain = process(first.parent), parentAgain.started == parent.started
        else { return nil }
        return AgentPeer(
            pid: pid, uid: uid, clientIsAppleNC: isNC,
            parentPID: first.parent, parentUID: parent.uid, parentPath: path, parentStarted: parent.started
        )
    }

    /// Whether a connection may be let in by "Always allow" for `registration`. `launcher` is
    /// the program expected to start `nc` (`registration.kind.launcher`); nil never admits.
    static func admits(_ peer: AgentPeer, as remembered: RememberedAgent, for registration: AgentRegistration,
                       launcher: String?, ownUID: UInt32 = getuid()) -> Bool {
        guard let launcher, remembered.registrationID == registration.id,
              peer.clientIsAppleNC, peer.uid == ownUID, peer.parentUID == ownUID, remembered.uid == ownUID,
              peer.parentName == launcher, remembered.launcherName == launcher,
              !neverLaunchers.contains(peer.parentName)
        else { return false }
        return matches(root: remembered.installRoot, path: peer.parentPath)
    }

    /// The launcher's path with each version-like segment as `*`, so an update keeps trust
    /// and another install asks again. Nil when the peer can't be remembered at all.
    static func installRoot(for peer: AgentPeer, launcher: String?, ownUID: UInt32 = getuid()) -> String? {
        guard let launcher, peer.clientIsAppleNC, peer.uid == ownUID,
              peer.parentUID == ownUID, peer.parentName == launcher, !neverLaunchers.contains(peer.parentName),
              peer.parentPath.hasPrefix("/")
        else { return nil }
        return (peer.parentPath as NSString).pathComponents.map { isVersionLike($0) ? "*" : $0 }.joined(separator: "/")
            .replacingOccurrences(of: "//", with: "/")
    }

    static func matches(root: String, path: String) -> Bool {
        let pattern = root.split(separator: "/", omittingEmptySubsequences: true)
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard pattern.count == parts.count, !pattern.isEmpty else { return false }
        for (want, have) in zip(pattern, parts) {
            if want == "*" {
                guard isVersionLike(String(have)) else { return false }
            } else if want != have {
                return false
            }
        }
        return true
    }

    /// "2.1.322", "0.162.1-aarch64-apple-darwin", or a build hash such as "c141a31688d6".
    static func isVersionLike(_ part: String) -> Bool {
        if part.range(of: #"^v?\d+(\.\d+)+([-+_][A-Za-z0-9._-]+)?$"#, options: .regularExpression) != nil { return true }
        return part.count >= 8 && part.count <= 64 && part.allSatisfy(\.isHexDigit) && part.contains(where: \.isNumber)
    }

    private static func isAppleNC(_ token: audit_token_t) -> Bool {
        var token = token
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("identifier \"com.apple.nc\" and anchor apple" as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func process(_ pid: pid_t) -> (parent: pid_t, uid: UInt32, started: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (pid_t(info.pbi_ppid), info.pbi_uid, info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
