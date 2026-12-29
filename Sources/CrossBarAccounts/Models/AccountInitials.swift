import Foundation

enum AccountInitials {
    /// Each account's badge, from the name the user gave it: its first letter, or its first two when
    /// another of the same accounts starts with the same letter.
    static func tags(for names: [String]) -> [String] {
        let letters = names.map { $0.filter { !$0.isWhitespace }.uppercased() }
        let firsts = letters.map { String($0.prefix(1)) }
        let counts = Dictionary(firsts.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(letters, firsts).map { name, first in
            counts[first, default: 0] > 1 ? String(name.prefix(2)) : first
        }
    }
}
