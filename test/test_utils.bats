#!/usr/bin/env bats
# Tests for utils.sh

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

setup_file() {
    # Install the required dependencies (the pihole CLI needs jq)
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
    "
    assert_success
}

setup() {
    TEST_TEMP_DIR="$(temp_make)"
}

teardown() {
    temp_del "${TEST_TEMP_DIR}"
}


# ---------------------------------------------------------------------------

@test "addOrEditKeyValPair adds and replaces key-value pairs correctly" {
    local outfile="${TEST_TEMP_DIR}/testoutput"
    bash -c "
        source /opt/pihole/utils.sh
        addOrEditKeyValPair '${outfile}' 'KEY_ONE' 'value1'
        addOrEditKeyValPair '${outfile}' 'KEY_TWO' 'value2'
        addOrEditKeyValPair '${outfile}' 'KEY_ONE' 'value3'
        addOrEditKeyValPair '${outfile}' 'KEY_FOUR' 'value4'
    "
    assert_file_exists "${outfile}"
    assert_file_contains "${outfile}" "KEY_ONE=value3"
    assert_file_contains "${outfile}" "KEY_TWO=value2"
    assert_file_contains "${outfile}" "KEY_FOUR=value4"
    assert_file_not_contains "${outfile}" "KEY_ONE=value1"
}

@test "getFTLPID returns -1 when FTL is not running" {
    run bash -c "
        source /opt/pihole/utils.sh
        getFTLPID
    "
    assert_output "-1"
}

@test "getFTLPID rejects a PID file that is not a plain number" {
    printf '%s' '1+a[$(touch /tmp/getFTLPID-injection)]' > /run/pihole-FTL.pid
    run bash -c "
        source /opt/pihole/utils.sh
        getFTLPID
    "
    rm -f /run/pihole-FTL.pid
    assert_output "-1"
}

@test "getFTLPID rejects a PID that does not belong to pihole-FTL" {
    sleep 30 3>&- &
    local pid=$!
    printf '%s' "${pid}" > /run/pihole-FTL.pid
    run bash -c "
        source /opt/pihole/utils.sh
        getFTLPID
    "
    kill "${pid}"
    rm -f /run/pihole-FTL.pid
    assert_output "-1"
}

@test "getFTLPID returns the PID of a running pihole-FTL" {
    bash -c 'printf pihole-FTL > /proc/$$/comm; sleep 30; :' 3>&- &
    local pid=$!
    for _ in $(seq 50); do
        [ "$(cat "/proc/${pid}/comm")" = "pihole-FTL" ] && break
        sleep 0.1
    done
    printf '%s' "${pid}" > /run/pihole-FTL.pid
    run bash -c "
        source /opt/pihole/utils.sh
        getFTLPID
    "
    pkill -P "${pid}"
    kill "${pid}" 2>/dev/null || true
    rm -f /run/pihole-FTL.pid
    assert_output "${pid}"
}

@test "pihole reloaddns does not evaluate the PID file" {
    printf '%s' '1+a[$(touch /tmp/reloaddns-injection)]' > /run/pihole-FTL.pid
    run bash -c "
        bash /opt/pihole/pihole reloaddns
    "
    rm -f /run/pihole-FTL.pid
    assert_file_not_exists /tmp/reloaddns-injection
}

# piholeEnable() is extracted and run against a stubbed API
blocking_fn() {
    local answer="${1}"
    shift
    printf '%s' "${answer}" > "${BATS_TEST_TMPDIR}/answer.json"
    sed -n '/^piholeEnable() {$/,/^}$/p' /opt/pihole/pihole > "${BATS_TEST_TMPDIR}/enable-function.sh"
    run bash -c "
        TICK='[ok]'; CROSS='[x]'
        LoginAPI() { :; }
        LogoutAPI() { :; }
        PostFTLData() { echo \"\$2\" > '${BATS_TEST_TMPDIR}/request.json'; cat '${BATS_TEST_TMPDIR}/answer.json'; }
        source '${BATS_TEST_TMPDIR}/enable-function.sh'
        piholeEnable \"\$@\"
    " bash "$@"
}

@test "pihole disable sends the timer in seconds and reports it" {
    blocking_fn '{"blocking":"disabled","timer":299.99998}' false 5m
    assert_success
    assert_output "  [ok] Pi-hole disabled for 300s"
    assert_equal "$(cat "${BATS_TEST_TMPDIR}/request.json")" '{ "blocking": false, "timer": 300 }'

    blocking_fn '{"blocking":"enabled","timer":null}' true ""
    assert_success
    assert_output "  [ok] Pi-hole enabled forever"
    assert_equal "$(cat "${BATS_TEST_TMPDIR}/request.json")" '{ "blocking": true, "timer": null }'
}

@test "pihole disable rejects a negative timer" {
    for timer in -5m -5s; do
        blocking_fn '{"blocking":"disabled","timer":null}' false "${timer}"
        assert_failure 1
        assert_output --partial "Unknown format for blocking timer!"
        assert_file_not_exists "${BATS_TEST_TMPDIR}/request.json"
    done
}

@test "pihole disable fails when FTL rejects the request" {
    blocking_fn '{"error":{"key":"body_error","message":"Invalid request: invalid timer","hint":null}}' false 5m
    assert_failure 1
    assert_output "  [x] Failed to change the blocking status: Invalid request: invalid timer"

    blocking_fn '' false 5m
    assert_failure 1
    assert_output "  [x] Failed to change the blocking status: No response from FTL"
}

@test "setFTLConfigValue and getFTLConfigValue round-trip" {
    # FTL must be installed for this test
    bash -c "
        source /opt/pihole/basic-install.sh
        create_pihole_user
        funcOutput=\$(get_binary_name)
        echo 'development' > /etc/pihole/ftlbranch
        binary=\"pihole-FTL\${funcOutput##*pihole-FTL}\"
        theRest=\"\${funcOutput%pihole-FTL*}\"
        FTLdetect \"\${binary}\" \"\${theRest}\"
    "
    run bash -c "
        source /opt/pihole/utils.sh
        setFTLConfigValue 'dns.upstreams' '[\"9.9.9.9\"]' > /dev/null
        getFTLConfigValue 'dns.upstreams'
    "
    assert_output --partial "[ 9.9.9.9 ]"
}
