#!/usr/bin/env bats
# Tests for the output of list.sh (pihole allow/deny)

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

setup_file() {
    # Install the required dependencies (list.sh needs jq)
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
    "
    assert_success
}

# list.sh talks to the API and parses its answer with jq. The functions are
# extracted and run against a stubbed API so that only the formatting of their
# output is tested.
list_fn() {
    local fn="${1}"
    sed -n "/^${fn}() {\$/,/^}\$/p" /opt/pihole/list.sh > "${BATS_TEST_TMPDIR}/list-function.sh"
    run bash -c "
        COL_BLUE='<B>'; COL_NC='</N>'; TICK='[ok]'; CROSS='[x]'; INFO='[i]'
        verbose=true; typeId=allow; kindId=exact
        LoginAPI() { :; }
        LogoutAPI() { :; }
        GetFTLData() { cat '${BATS_TEST_TMPDIR}/answer.json'; }
        PostFTLData() { cat '${BATS_TEST_TMPDIR}/answer.json'; }
        domList=(example.com)
        source '${BATS_TEST_TMPDIR}/list-function.sh'
        ${fn}
    "
}

@test "list.sh lists domains with their comment, groups and dates" {
    jq --null-input --compact-output '{domains: [
        {domain: "a.example.com", comment: "plain", groups: [0, 2], date_added: 1700000000, date_modified: 1700000100},
        {domain: "b.example.com", comment: null, groups: [0], date_added: 1, date_modified: 2},
        {domain: "(\\.|^)c\\.example\\.com$", comment: "", groups: [], date_added: 3, date_modified: 4}
    ]}' > "${BATS_TEST_TMPDIR}/answer.json"

    list_fn Displaylist
    assert_success
    assert_line --index 0 "  [ok] Found 3 domain(s) in the exact allowlist:"
    assert_line "    - <B>\"a.example.com\"</N>"
    assert_line "      Comment: \"plain\""
    assert_line "      Groups: [0,2]"
    assert_line "      Added: $(date -d @1700000000)"
    assert_line "      Last modified: $(date -d @1700000100)"
    assert_line "      Comment: null"
    # echo -e turns the JSON-escaped "\\" into a single backslash
    assert_line "    - <B>\"(\\.|^)c\\.example\\.com\$\"</N>"
    assert_line "      Comment: \"\""
    assert_line "      Groups: []"
    assert_equal "${#lines[@]}" 16
}

@test "list.sh keeps comments with quotes, backslashes, tabs and accents on one entry" {
    jq --null-input --compact-output '{domains: [
        {domain: "a.example.com", comment: "say \"hi\" \\ back\ttab é", groups: [0], date_added: 1, date_modified: 2},
        {domain: "b.example.com", comment: "second", groups: [0], date_added: 1, date_modified: 2}
    ]}' > "${BATS_TEST_TMPDIR}/answer.json"

    list_fn Displaylist
    assert_success
    assert_line "    - <B>\"a.example.com\"</N>"
    assert_line "    - <B>\"b.example.com\"</N>"
    assert_line "      Comment: \"second\""
    assert_equal "${#lines[@]}" 11
}

@test "list.sh reports an empty list" {
    echo '{"domains": []}' > "${BATS_TEST_TMPDIR}/answer.json"

    list_fn Displaylist
    assert_success
    assert_output "  [i] No domains found in the exact allowlist"
}

@test "list.sh prints both successful and failed items in a mixed batch" {
    cat > "${BATS_TEST_TMPDIR}/answer.json" <<'JSON'
{"processed": {"success": [{"item":"new.example"}], "errors": [
    {"item":"first.example","error":"The item is already present"},
    {"item":"second.example","error":"UNIQUE constraint failed: domainlist.domain, domainlist.type"}
]}}
JSON
    list_fn AddDomain
    assert_success
    assert_line --index 1 "    - <B>new.example</N>"
    assert_line --index 2 "  [x] Failed to add 2 domain(s):"
    assert_line --index 3 "    - <B>first.example</N>"
    assert_line --index 4 "      The item is already present"
    assert_line --index 5 "    - <B>second.example</N>"
    assert_line --index 6 "      Domain already in the specified list"
}

@test "list.sh reports a rejected batch even without per-item results" {
    echo '{"error":{"message":"Could not add to gravity database","hint":"database is locked"}}' > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn AddDomain
    assert_failure 1
    assert_output "  [x] Failed to add domain(s): Could not add to gravity database: database is locked"
}

@test "list.sh prints the reason and the domain if a domain is invalid" {
    echo '{"error":{"key":"bad_request","message":"Invalid domain","hint":"under_score..test"}}' > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn AddDomain
    assert_failure 1
    assert_output "  [x] Failed to add domain(s): Invalid domain: under_score..test"
}

@test "list.sh fails if FTL does not respond" {
    : > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn AddDomain
    assert_failure 1
    assert_output "  [x] Failed to add domain(s): No response from FTL"

    printf 000 > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn RemoveDomain
    assert_failure 1
    assert_output "  [x] Failed to remove domain(s): No response from FTL"
}

@test "list.sh accepts a domain that is already on the list" {
    echo '{"error":{"message":"Could not add to gravity database","hint":"The item is already present"}}' > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn AddDomain
    assert_success
    assert_output "  [ok] Domain(s) already on the exact allowlist"
}

@test "list.sh reports a failed removal" {
    # RemoveDomain asks for the HTTP status, which is appended to the answer
    printf '{"error":{"key":"database_error","message":"Could not remove domain","hint":null}}500' > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn RemoveDomain
    assert_failure 1
    assert_output --partial "Could not remove domain"

    printf 204 > "${BATS_TEST_TMPDIR}/answer.json"
    list_fn RemoveDomain
    assert_success
    assert_output --partial "Domain(s) removed"
}

@test "list.sh lists every domain it added" {
    echo '{"processed": {"success": [{"item": "a.example.com"}, {"item": "b.example.com"}], "errors": []}}' > "${BATS_TEST_TMPDIR}/answer.json"

    list_fn AddDomain
    assert_success
    assert_line --index 0 "  [ok] Added 2 domain(s):"
    assert_line --index 1 "    - <B>a.example.com</N>"
    assert_line --index 2 "    - <B>b.example.com</N>"
}

@test "tab completion offers remove for allow and deny" {
    run bash -c '
        source /etc/.pihole/advanced/bash-completion/pihole.bash
        for command in allow deny; do
            COMP_WORDS=(pihole "${command}" "")
            COMP_CWORD=2
            _pihole
            echo "${command}: ${COMPREPLY[*]}"
        done
    '
    assert_success
    assert_line "allow: remove --quiet --list --help"
    assert_line "deny: remove --quiet --list --help"
}

@test "query.sh displays adlist addresses containing commas" {
    sed -n '/^GenerateOutput() {$/,/^}$/p' /opt/pihole/query.sh > "${BATS_TEST_TMPDIR}/query-function.sh"

    run sh -c '
        domain=target.example.com
        partial=true
        . "$1"
        GenerateOutput "$2"
    ' sh "${BATS_TEST_TMPDIR}/query-function.sh"         '{"search":{"domains":[],"gravity":[{"address":"https://lists.example.com/a,b","type":"block","domain":"target.example.com"}]}}'

    assert_success
    assert_line "  - https://lists.example.com/a,b (block)"
    assert_line "    - target.example.com"
}

@test "list.sh turns a wildcard into a regex that matches the queried names" {
    sed -n '/^CreateDomainList() {$/,/^}$/p' /opt/pihole/list.sh > "${BATS_TEST_TMPDIR}/wildcard-function.sh"
    # pihole-FTL only converts names in a UTF-8 locale
    # shellcheck disable=SC2016 # Expand the variables inside the child shell.
    run bash -c '
        pihole-FTL() { [[ "${LC_ALL}" == C.UTF-8 && "$*" == "idn2 münchen.de" ]] && echo xn--mnchen-3ya.de; }
        source "$1"
        export LC_ALL=C
        wildcard=true
        domList=()
        for domain in example.com "*.example.com" münchen.de "*.münchen.de" "bad ü"; do CreateDomainList "${domain}"; done
        wildcard=false
        CreateDomainList "*.example.com"
        printf "%s\n" "${domList[@]}"
    ' bash "${BATS_TEST_TMPDIR}/wildcard-function.sh"
    assert_success
    assert_output '(\.|^)example\.com$
(\.|^)example\.com$
(\.|^)xn--mnchen-3ya\.de$
(\.|^)xn--mnchen-3ya\.de$
(\.|^)bad ü$
*.example.com'
}
