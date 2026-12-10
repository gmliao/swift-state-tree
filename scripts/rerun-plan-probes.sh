#!/usr/bin/env bash
# Rerun standalone Swift plan probes. Usage: scripts/rerun-plan-probes.sh [probe ... | --self-test]
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

rerun() {
    local source=$1 marker=$2 flags varies=0 mode_given=0
    flags=${marker#'// probe: swiftc'}
    if [[ $flags == *', output varies' ]]; then
        varies=1
        flags=${flags%', output varies'}
    fi

    # Marker flags are whitespace-separated arguments, never shell code or globs.
    set --
    if [[ $flags == *[![:blank:]]* ]]; then
        local -a words
        read -r -a words <<< "$flags"
        set -- "${words[@]}"
    fi
    # Swift 6 mode unless the marker names the language mode the probe was recorded in.
    local flag typecheck=0
    for flag in "$@"; do
        [[ $flag == -typecheck ]] && typecheck=1
        [[ $flag == -swift-version ]] && mode_given=1
    done
    if [[ ${mode_given:-0} == 0 ]]; then
        set -- -swift-version 6 "$@"
    fi
    if [[ $typecheck == 1 ]]; then
        "${SWIFTC:-swiftc}" "$@" "$source"
        return $?
    fi

    "${SWIFTC:-swiftc}" "$@" "$source" -o "$tmp/bin" || return 1
    "$tmp/bin" > "$tmp/actual" || return 1
    if [[ $varies == 0 ]]; then
        sed '1d; /^[#$]/d' "${source%.swift}.out" > "$tmp/expected" || return 1
        diff -u "$tmp/expected" "$tmp/actual" || return 1
    fi
}

self_test() {
    local script=$0 source="$tmp/P-fixture.swift" output="$tmp/P-fixture.out"
    local status=0 name expected marker diagnostic result actual
    cat > "$tmp/swiftc" <<'FAKE'
#!/usr/bin/env bash
set -eu
[[ $1 == -swift-version && ( $2 == 6 || $2 == 5 ) ]] || exit 2
shift 2
if [[ $1 == -typecheck ]]; then
    [[ $# == 2 ]] || exit 2
    exit "${TYPECHECK_STATUS:-0}"
fi
[[ $# == 3 && $2 == -o ]] || exit 2
printf '#!/usr/bin/env bash\nprintf "actual\\n"\n' > "$3"
chmod +x "$3"
FAKE
    chmod +x "$tmp/swiftc"
    printf '# header\n# note\n$ command\nrecorded\n' > "$output"
    while IFS='|' read -r name marker expected result diagnostic; do
        printf '// probe: swiftc%s\n' "$marker" > "$source"
        actual=0
        SWIFTC="$tmp/swiftc" TYPECHECK_STATUS="$result" "$script" "$source" > "$tmp/log" 2>&1 || actual=$?
        if [[ $actual == "$expected" ]] && grep -qF -- "$diagnostic" "$tmp/log"; then
            printf 'ok self-test: %s\n' "$name"
        else
            printf 'FAIL self-test: %s\n' "$name"
            cat "$tmp/log"
            status=1
        fi
    done <<'CASES'
mismatched stdout fails||1|0|+actual
variable stdout passes|, output varies|0|0|ok /
typecheck success passes| -typecheck|0|0|ok /
typecheck failure fails| -typecheck|1|1|FAIL /
an explicit language mode replaces Swift 6| -swift-version 5 -typecheck|0|0|ok /
CASES
    return "$status"
}

if [[ ${1:-} == --self-test ]]; then
    self_test
    exit
fi

if [[ $# == 0 ]]; then
    cd "$(dirname "$0")/.."
    find Notes/plans/probes -type f -name 'P*.swift' -print0 > "$tmp/paths"
else
    printf '%s\0' "$@" > "$tmp/paths"
fi

passed=0 failed=0
marker_pattern='^// probe: swiftc([[:blank:]]|, output varies$|$)'
while IFS= read -r -d '' source; do
    if [[ ! -f $source ]]; then
        printf 'FAIL %s (file not found)\n' "$source"
        failed=$((failed + 1))
        continue
    fi
    marker=
    IFS= read -r marker < "$source" || true
    if [[ ! $marker =~ $marker_pattern ]]; then
        continue
    fi
    # The compiler and program must not consume the path list from stdin.
    if rerun "$source" "$marker" </dev/null; then
        printf 'ok %s\n' "$source"
        passed=$((passed + 1))
    else
        printf 'FAIL %s\n' "$source"
        failed=$((failed + 1))
    fi
done < "$tmp/paths"
printf 'plan probe rerun: %s passed, %s failed\n' "$passed" "$failed"
[[ $failed == 0 ]]
