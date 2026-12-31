import Darwin

/// Whether other people have an account on this Mac. Their programs can open the web dashboard as its user: the
/// server can't tell them from Tailscale.
enum OtherUsers {
    struct Account {
        var name: String
        var id: uid_t
        var shell: String
    }

    /// Whether one of `accounts` is a person other than `own`. The accounts of macOS and of installed software
    /// have low numbers, a name with `_` or no shell.
    static func exist(in accounts: [Account] = all(), own: uid_t = getuid()) -> Bool {
        accounts.contains {
            $0.id != own && $0.id >= 501 && $0.id <= uid_t(Int32.max) && !$0.name.hasPrefix("_")
                && !$0.shell.hasSuffix("/false") && !$0.shell.hasSuffix("/nologin")
        }
    }

    private static func all() -> [Account] {
        var accounts: [Account] = []
        setpwent()
        defer { endpwent() }
        while let entry = getpwent() {
            accounts.append(Account(
                name: String(cString: entry.pointee.pw_name), id: entry.pointee.pw_uid, shell: String(cString: entry.pointee.pw_shell)))
        }
        return accounts
    }
}
