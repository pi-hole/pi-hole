#!/usr/bin/env bats
# Tests for the output of query.sh (pihole -q)

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'bats_helper.bash'

setup_file() {
    # Install the required dependencies (query.sh needs jq)
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
    "
    assert_success
}

@test "query.sh shows whether a matching list entry is exact or regex" {
    jq --null-input --compact-output '{search: {domains: [
        {domain: "ads1.example.com", type: "allow", kind: "exact"},
        {domain: "(\\.|^)example\\.com$", type: "deny", kind: "regex"},
        {domain: "^ads?[0-9]{1,2}\\.", type: "deny", kind: "regex"}
    ], gravity: []}}' > "${BATS_TEST_TMPDIR}/answer.json"
    sed -n '/^GenerateOutput() {$/,/^}$/p' /opt/pihole/query.sh > "${BATS_TEST_TMPDIR}/query-function.sh"

    run sh -c "
        COL_BLUE=''; COL_GREEN=''; COL_RED=''; COL_NC=''
        partial=false; domain=ads1.example.com
        . '${BATS_TEST_TMPDIR}/query-function.sh'
        GenerateOutput \"\$(cat '${BATS_TEST_TMPDIR}/answer.json')\"
    "
    assert_success
    assert_line "  - ads1.example.com (type: exact allow domain)"
    assert_line "  - (\\.|^)example\\.com\$ (type: regex deny domain)"
    assert_line "  - ^ads?[0-9]{1,2}\\. (type: regex deny domain)"
}

@test "pihole -q preserves commas, rule kinds and disabled entries and reports limited results" {
    sed -n '/^GenerateOutput() {$/,/^}$/p' /opt/pihole/query.sh > "${BATS_TEST_TMPDIR}/query.sh"
    cat > "${BATS_TEST_TMPDIR}/answer.json" <<'JSON'
{"search": {
    "domains": [{"domain":"^ad[0-9]{1,3}\\.example$","kind":"regex","type":"deny","enabled":true},
                {"domain":"ad12.example","kind":"exact","type":"allow","enabled":false}],
    "gravity": [{"address":"https://example.com/a,b","type":"block","domain":"ad12.example"}],
    "results": {"total": 42}
}}
JSON
    run sh -c '
        . "$1"
        domain=ad12.example
        partial=false
        GenerateOutput "$(cat "$2")"
    ' sh "${BATS_TEST_TMPDIR}/query.sh" "${BATS_TEST_TMPDIR}/answer.json"
    assert_success
    assert_line '  - ^ad[0-9]{1,3}\.example$ (type: regex deny domain)'
    assert_line '  - ad12.example (type: exact allow domain) (disabled)'
    assert_line '  - https://example.com/a,b (block)'
    assert_line '    - ad12.example'
    assert_line 'Showing 3 of 42 matches.'
}

@test "pihole -q returns a failure when FTL cannot run the search" {
    sed -n '/^Main() {$/,/^}$/p' /opt/pihole/query.sh > "${BATS_TEST_TMPDIR}/main.sh"
    run sh -c '
        . "$1"
        LoginAPI() { :; }
        GetFTLData() { echo 500; }
        LogoutAPI() { :; }
        domain=example.com
        Main
    ' sh "${BATS_TEST_TMPDIR}/main.sh"
    assert_failure 1
    assert_output --partial "Search failed (HTTP status 500)"
}
