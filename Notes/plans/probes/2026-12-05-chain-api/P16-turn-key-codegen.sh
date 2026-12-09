#!/usr/bin/env bash
# P16 (#1180): the generated == and hash(into:) of @TurnKey against the compiler's synthesis at -O.
# Run from any empty directory: writes gen.swift (the members as the macro generates them at
# da54318b, the helpers inlined as H) and syn.swift (synthesized), then counts each function's
# arm64 instructions. A function that tail-calls its specialized clone (Tf4nnd_n) is counted by the clone.
set -euo pipefail
cat > gen.swift <<'SWIFT'
public enum H {
    @inlinable @inline(__always) public static func equal<T: Equatable>(_ a: T, _ b: T) -> Bool { a == b }
    @inlinable @inline(__always) public static func hash<T: Hashable>(_ v: T, into h: inout Hasher) { h.combine(v) }
}
public struct K: Hashable {
    public var a: Int
    public var b: String
    public static func == (lhs: Self, rhs: Self) -> Swift::Bool {
        guard H.equal(lhs.a, rhs.a) else { return false }
        guard H.equal(lhs.b, rhs.b) else { return false }
        return true
    }
    public func hash(into hasher: inout Swift::Hasher) { H.hash(self.a, into: &hasher); H.hash(self.b, into: &hasher) }
}
public enum E: Hashable {
    case room(Int), name(String, Int)
    public static func == (lhs: Self, rhs: Self) -> Swift::Bool {
        switch lhs {
        case let .room(l0):
            guard case let .room(r0) = rhs else { return false }
            guard H.equal(l0, r0) else { return false }
            return true
        case let .name(l0, l1):
            guard case let .name(r0, r1) = rhs else { return false }
            guard H.equal(l0, r0) else { return false }
            guard H.equal(l1, r1) else { return false }
            return true
        }
    }
    public func hash(into hasher: inout Swift::Hasher) {
        switch self {
        case let .room(l0): H.hash(0 as Swift::UInt, into: &hasher); H.hash(l0, into: &hasher)
        case let .name(l0, l1): H.hash(1 as Swift::UInt, into: &hasher); H.hash(l0, into: &hasher); H.hash(l1, into: &hasher)
        }
    }
}
SWIFT
cat > syn.swift <<'SWIFT'
public struct K: Hashable { public var a: Int; public var b: String }
public enum E: Hashable { case room(Int), name(String, Int) }
SWIFT
for f in gen syn; do swiftc -O -parse-as-library -module-name M -emit-assembly "$f.swift" -o "$f.s"; done
# The mangled names below start with a literal `$s` (SC2016: no expansion is meant).
count() { # file symbol: instructions, following a lone tail call to its clone
    local body; body=$(awk -v n="$2:" 'index($0,n)==1{p=1;next} p&&/\.cfi_endproc/{exit} p&&/^\t[a-z]/' "$1.s")
    if [[ $(printf '%s\n' "$body" | grep -c .) == 1 && $body == *Tf4nnd_n ]]; then count "$1" "${body##*b	}"; return; fi
    printf '%s\n' "$body" | grep -c .
}
# shellcheck disable=SC2016
echo "struct ==          generated $(count gen '_$s1M1KV2eeoiySbAC_ACtFZ')  synthesized $(count syn '_$s1M1KV23__derived_struct_equalsySbAC_ACtFZ')"
# shellcheck disable=SC2016
echo "struct hash(into:) generated $(count gen '_$s1M1KV4hash4intoys6HasherVz_tF')  synthesized $(count syn '_$s1M1KV4hash4intoys6HasherVz_tF')"
# shellcheck disable=SC2016
echo "enum ==            generated $(count gen '_$s1M1EO2eeoiySbAC_ACtFZ')  synthesized $(count syn '_$s1M1EO21__derived_enum_equalsySbAC_ACtFZ')"
# shellcheck disable=SC2016
echo "enum hash(into:)   generated $(count gen '_$s1M1EO4hash4intoys6HasherVz_tF')  synthesized $(count syn '_$s1M1EO4hash4intoys6HasherVz_tF')"
