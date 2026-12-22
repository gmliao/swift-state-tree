#!/usr/bin/env bash
# Builds each snippet in scripts/must-not-compile/ as its own target of a throwaway SwiftPM
# package that depends on this repository by path, and checks the outcome its first line names:
#   // expect: compiles               the snippet must build, with no warning (-warnings-as-errors)
#   // expect-error: <text>           the build must fail with an error line containing <text>
#                                     (not the source excerpt the compiler echoes beside it)
# Prelude.swift is compiled into every snippet's target. SwiftPM resolves the dependencies'
# module maps itself, on macOS and Linux alike.
# Two sets: the snippets in scripts/must-not-compile/ build against SwiftStateTree (Swift 5 mode),
# and those in scripts/must-not-compile/turns/ against SwiftStateTurns (Swift 6 mode, with their
# own Prelude.swift). A third set, scripts/must-not-compile/flows/, checks the flow engine's
# `package` API (a worker's act, D64): a package that depends on this one by path can't see
# `package` declarations, so its snippets are compiled with swiftc against the modules the
# library build left, under this repository's package name, with SIL diagnostics on
# (`-emit-sil -wmo`: the region-isolation checks are a SIL pass, which `-typecheck` skips).
# An error inside a macro's expansion (`macro expansion @PlainData:…`, no
# file path) counts as the snippet's: a snippet's target builds only it and its prelude, and no
# prelude uses a macro. The package and its build live under
# .build/must-not-compile/ (the first run builds the library there; later runs are incremental).
# The libraries are built first, once: if they don't build, the script prints their errors and
# stops before any snippet, which would otherwise each fail for that one reason.
# Usage, from anywhere: scripts/check-must-not-compile.sh
# A partial run while working on a snippet (#1748): MUST_NOT_COMPILE_ONLY names what to run, one or
# more entries separated by spaces. An entry is a set (`tree`, `turns` or `flows`; `tree` is the
# SwiftStateTree set) or a snippet's path under scripts/must-not-compile/. Name a changed snippet's
# control with it:
#   MUST_NOT_COMPILE_ONLY=flows scripts/check-must-not-compile.sh
#   MUST_NOT_COMPILE_ONLY="turns/a.swift turns/a-compiles.swift" scripts/check-must-not-compile.sh
# An entry that matches no snippet stops the script before any build, and so does an empty value.
# The last line then says the run was partial, and how many of the snippets ran. The gate is the
# run without the variable; CI doesn't set it. Without a `tree` snippet only SwiftStateTurns is
# built, not SwiftStateTree.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
snippets_dir="$root/scripts/must-not-compile"
turns_dir="$snippets_dir/turns"
flows_dir="$snippets_dir/flows"
work="$root/.build/must-not-compile"
package="$work/package"
scratch="$work/build"
# A path dependency's identity is its directory's name, lowercased.
identity="$(basename "$root" | tr '[:upper:]' '[:lower:]')"

snippets=()
for dir in "$snippets_dir" "$turns_dir"; do
    for snippet in "$dir"/*.swift; do
        [[ "$(basename "$snippet")" == Prelude.swift ]] && continue
        snippets+=("$snippet")
    done
done

flow_snippets=()
for snippet in "$flows_dir"/*.swift; do
    [[ "$(basename "$snippet")" == Prelude.swift ]] && continue
    flow_snippets+=("$snippet")
done
total=$((${#snippets[@]} + ${#flow_snippets[@]}))

# A partial run (MUST_NOT_COMPILE_ONLY): keeps the snippets an entry names, in the full run's
# order, and refuses an entry that names none.
partial=0
needs_tree=1
if [[ -n "${MUST_NOT_COMPILE_ONLY+set}" ]]; then
    partial=1
    entries=()
    read -r -d '' -a entries <<<"$MUST_NOT_COMPILE_ONLY" || true
    if [[ ${#entries[@]} -eq 0 ]]; then
        echo "check-must-not-compile: MUST_NOT_COMPILE_ONLY is set but names nothing; unset it for the full run" >&2
        exit 2
    fi
    # Whether entry $1 names the snippet at path $2 under the snippets directory.
    entry_names() {
        case "$1" in
            tree) [[ "$2" != */* ]] ;;
            turns | flows) [[ "$2" == "$1"/* ]] ;;
            *) [[ "$2" == "$1" ]] ;;
        esac
    }
    unmatched=0
    for entry in "${entries[@]}"; do
        found=0
        for snippet in "${snippets[@]}" "${flow_snippets[@]}"; do
            if entry_names "$entry" "${snippet#"$snippets_dir"/}"; then found=1; break; fi
        done
        if [[ $found -eq 0 ]]; then
            echo "check-must-not-compile: MUST_NOT_COMPILE_ONLY: no snippet matches '$entry' (a set: tree, turns, flows; or a path under scripts/must-not-compile/)" >&2
            unmatched=1
        fi
    done
    [[ $unmatched -eq 0 ]] || exit 2
    selected() {
        local entry
        for entry in "${entries[@]}"; do
            if entry_names "$entry" "${1#"$snippets_dir"/}"; then return 0; fi
        done
        return 1
    }
    kept=()
    kept_flows=()
    needs_tree=0
    for snippet in "${snippets[@]}"; do
        if selected "$snippet"; then
            kept+=("$snippet")
            if [[ "$(dirname "$snippet")" == "$snippets_dir" ]]; then needs_tree=1; fi
        fi
    done
    for snippet in "${flow_snippets[@]}"; do
        if selected "$snippet"; then kept_flows+=("$snippet"); fi
    done
    # Bash before 4.4 calls an empty array unbound under `set -u`, hence the `+` forms from here on.
    snippets=(${kept[@]+"${kept[@]}"})
    flow_snippets=(${kept_flows[@]+"${kept_flows[@]}"})
fi

is_turns() { [[ "$(dirname "$1")" == "$turns_dir" ]]; }

# One target per snippet, named after its file and its set.
target_name() {
    local base
    base="$(basename "$1" .swift)"
    if is_turns "$1"; then echo "Turns_${base//-/_}"; else echo "Snippet_${base//-/_}"; fi
}

# A target with no code that depends on both libraries: building it builds them once.
library_target="MustNotCompileLibraries"

rm -rf "$package"
mkdir -p "$package/Sources"
{
    echo '// swift-tools-version: 6.0'
    echo '// Generated by scripts/check-must-not-compile.sh; not part of the repository.'
    echo 'import PackageDescription'
    echo 'let package = Package('
    echo '    name: "MustNotCompile",'
    echo '    platforms: [.macOS(.v15)],'
    echo "    dependencies: [.package(path: \"$root\")],"
    echo '    targets: ['
    for snippet in ${snippets[@]+"${snippets[@]}"}; do
        name="$(target_name "$snippet")"
        # A snippet that must compile must also compile without a warning: the macros' expansions
        # must not warn under -warnings-as-errors (a deprecated field read by @PlainData's check).
        strict=""
        if [[ "$(head -n 1 "$snippet")" == "// expect: compiles" ]]; then strict=', .unsafeFlags(["-warnings-as-errors"])'; fi
        if is_turns "$snippet"; then
            echo "        .target(name: \"$name\", dependencies: [.product(name: \"SwiftStateTurns\", package: \"$identity\")], swiftSettings: [.swiftLanguageMode(.v6)$strict]),"
        else
            echo "        .target(name: \"$name\", dependencies: [.product(name: \"SwiftStateTree\", package: \"$identity\")], swiftSettings: [${strict#, }]),"
        fi
    done
    # The libraries the snippets import, built once before them (`library_target`).
    # A partial run without a SwiftStateTree snippet needs only SwiftStateTurns.
    tree_library=""
    if [[ $needs_tree -eq 1 ]]; then tree_library=".product(name: \"SwiftStateTree\", package: \"$identity\"), "; fi
    echo "        .target(name: \"$library_target\", dependencies: [$tree_library.product(name: \"SwiftStateTurns\", package: \"$identity\")]),"
    echo '    ],'
    echo '    swiftLanguageModes: [.v5]'
    echo ')'
} > "$package/Package.swift"
# The repository's pins, so the dependencies resolve to the versions it builds with.
cp "$root/Package.resolved" "$package/Package.resolved"
for snippet in ${snippets[@]+"${snippets[@]}"}; do
    name="$(target_name "$snippet")"
    mkdir -p "$package/Sources/$name"
    cp "$(dirname "$snippet")/Prelude.swift" "$package/Sources/$name/Prelude.swift"
    cp "$snippet" "$package/Sources/$name/$(basename "$snippet")"
done

mkdir -p "$package/Sources/$library_target"
echo '// The libraries the snippets import; no code of its own.' > "$package/Sources/$library_target/Libraries.swift"

# The libraries first: if they don't build, every snippet would fail for that one reason, slowly,
# with a misleading line each. Stop with the build's own errors instead.
set +e
output="$(swift build --package-path "$package" --scratch-path "$scratch" --target "$library_target" 2>&1)"
status=$?
set -e
if [[ $status -ne 0 ]]; then
    # The located `file:line:col: error:` lines first: swift-build's `error: SwiftCompile …
    # failed` summaries could crowd them out of the first 10. The compiler colours its
    # diagnostics (`…:130:27: \e[1;31merror:`), so the colour codes go before matching.
    # LC_ALL=C: in a UTF-8 locale BSD sed aborts on a byte that isn't valid UTF-8.
    output="$(LC_ALL=C sed -E $'s/\x1b\\[[0-9;]*m//g' <<<"$output")"
    errors="$({ grep -E -- ':[0-9]+:[0-9]+: error:' <<<"$output"; grep -F -- "error:" <<<"$output" | grep -v -E -- ':[0-9]+:[0-9]+: error:'; } || true)"
    if [[ -n "$errors" ]]; then
        echo "must-not-compile: the library doesn't build; not checking snippets"
        echo "$errors" | sed -n 1,10p
    else
        echo "must-not-compile: the library doesn't build (exit $status); not checking snippets"
        echo "$output" | tail -n 10
    fi
    exit 1
fi

# The products directory of the snippets' build, where the libraries' modules are.
build_products() { swift build --package-path "$package" --scratch-path "$scratch" --show-bin-path; }

failures=0
# Judges one snippet's build: its file name, the build's exit status and its output.
judge() {
    local name="$1" header="$2" status="$3" output="$4" errors expected
    errors="$(grep -F -- "error:" <<<"$output" || true)"
    case "$header" in
        "// expect: compiles")
            if [[ $status -ne 0 ]]; then
                echo "FAIL $name: expected to compile, got:"
                echo "${errors:-$output}" | sed -n 1,5p
                failures=$((failures + 1))
            else
                echo "ok   $name compiles"
            fi
            ;;
        "// expect-error: "*)
            expected="${header#// expect-error: }"
            if [[ $status -eq 0 ]]; then
                echo "FAIL $name: compiled, expected an error containing: $expected"
                failures=$((failures + 1))
            elif ! grep -F -q -- "$expected" <<<"$errors"; then
                echo "FAIL $name: failed without the expected error ($expected); got:"
                echo "${errors:-$output}" | sed -n 1,5p
                failures=$((failures + 1))
            # The error must come from the snippet, not from the library or the setup.
            elif ! grep -F -- "$expected" <<<"$errors" | grep -E "/$name:|^macro expansion @" >/dev/null; then
                echo "FAIL $name: the expected error is not in the snippet; got:"
                echo "$errors" | sed -n 1,5p
                failures=$((failures + 1))
            else
                echo "ok   $name refused: $expected"
            fi
            ;;
        *)
            echo "FAIL $name: its first line names no expectation"
            failures=$((failures + 1))
            ;;
    esac
}

for snippet in ${snippets[@]+"${snippets[@]}"}; do
    target="$(target_name "$snippet")"
    set +e
    output="$(swift build --package-path "$package" --scratch-path "$scratch" --target "$target" 2>&1)"
    status=$?
    set -e
    judge "$(basename "$snippet")" "$(head -n 1 "$snippet")" "$status" "$output"
done

# The flows set: swiftc against the library build's modules, as this repository's package (its
# identity, as SwiftPM spells a package name: every character outside [A-Za-z0-9_] becomes `_`).
package_name="$(tr -c 'A-Za-z0-9_\n' '_' <<<"$identity")"
# The build's products directory, and any directory under it that holds the turn library's module
# (a build system that keeps modules apart in a subdirectory).
products="$(build_products)"
module_dirs=()
while IFS= read -r module; do
    module_dirs+=(-I "$(dirname "$module")")
done < <(find "$products" -maxdepth 2 -name SwiftStateTurns.swiftmodule 2>/dev/null | sort -u)
if [[ ${#module_dirs[@]} -eq 0 ]]; then
    echo "must-not-compile: the library build left no SwiftStateTurns.swiftmodule in $products"
    exit 1
fi
# The toolchain on PATH, the one `swift build` above used (not `xcrun`, which may pick another).
swiftc_command=(swiftc)
for snippet in ${flow_snippets[@]+"${flow_snippets[@]}"}; do
    # As in the other sets, a snippet that must compile must compile without a warning.
    strict=()
    if [[ "$(head -n 1 "$snippet")" == "// expect: compiles" ]]; then strict=(-warnings-as-errors); fi
    set +e
    output="$("${swiftc_command[@]}" -swift-version 6 -emit-sil -wmo -module-name FlowSnippet "${strict[@]+"${strict[@]}"}" \
        -package-name "$package_name" "${module_dirs[@]}" "$flows_dir/Prelude.swift" "$snippet" -o /dev/null 2>&1)"
    status=$?
    set -e
    output="$(LC_ALL=C sed -E $'s/\x1b\\[[0-9;]*m//g' <<<"$output")"
    judge "$(basename "$snippet")" "$(head -n 1 "$snippet")" "$status" "$output"
done
snippets+=(${flow_snippets[@]+"${flow_snippets[@]}"})

if [[ $partial -eq 1 ]]; then
    ran="check-must-not-compile: PARTIAL run (MUST_NOT_COMPILE_ONLY=\"${entries[*]}\"), not the full check: ${#snippets[@]} of $total snippets ran"
    if [[ $failures -ne 0 ]]; then
        echo "$ran, $failures failed"
        exit 1
    fi
    echo "$ran, all as expected"
    exit 0
fi
if [[ $failures -ne 0 ]]; then
    echo "check-must-not-compile: $failures of ${#snippets[@]} snippets failed"
    exit 1
fi
echo "check-must-not-compile: ${#snippets[@]} snippets as expected"
