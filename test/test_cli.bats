#!/usr/bin/env bats
# Tests for the pihole command and the API functions it uses (api.sh)

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

SEATS_EXCEEDED='{"error":{"key":"api_seats_exceeded","message":"API seats exceeded","hint":null}}'
LOGGED_IN='{"session":{"valid":true,"sid":"abc"}}'

setup_file() {
    # Install the required dependencies (api.sh needs jq)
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
    mkdir -p /etc/pihole "${BATS_TEST_TMPDIR}/shim"
    if [[ -f /etc/pihole/cli_pw ]]; then
        mv /etc/pihole/cli_pw "${BATS_TEST_TMPDIR}/cli_pw.orig"
    fi
    echo secret > /etc/pihole/cli_pw

    # Settings written by the command are kept in ${BATS_TEST_TMPDIR}/config
    cat > "${BATS_TEST_TMPDIR}/shim/pihole-FTL" <<EOF
#!/bin/sh
if [ "\$2" = "-q" ]; then
    [ "\$3" = "dns.port" ] && echo 53
    [ "\$3" = "dns.blocking.active" ] && echo true
    exit 0
fi
printf '%s=<%s>\n' "\$2" "\$3" >> "${BATS_TEST_TMPDIR}/config"
EOF
    cat > "${BATS_TEST_TMPDIR}/shim/dig" <<'EOF'
#!/bin/sh
printf '"http://localhost:80/api/"\n'
EOF
    # A login is answered with ${LOGIN}, any other request with status ${STATUS}
    cat > "${BATS_TEST_TMPDIR}/shim/curl" <<EOF
#!/bin/sh
echo "\$*" >> "${BATS_TEST_TMPDIR}/requests"
case "\$*" in
    *"-X POST"*"/auth "*) printf '%s\n' "\${LOGIN}" ;;
    *">>"*) printf '{"session":{"valid":false,"totp":false}}>>401' ;;
    *) printf '{"blocking":"disabled","timer":null}%s' "\${STATUS:-200}" ;;
esac
EOF
    chmod 755 "${BATS_TEST_TMPDIR}"/shim/*
    export PATH="${BATS_TEST_TMPDIR}/shim:${PATH}"
}

teardown() {
    rm -f /etc/pihole/cli_pw
    if [[ -f "${BATS_TEST_TMPDIR}/cli_pw.orig" ]]; then
        mv "${BATS_TEST_TMPDIR}/cli_pw.orig" /etc/pihole/cli_pw
    fi
}

@test "pihole setpassword keeps the password when there is no input" {
    run bash -c "bash /opt/pihole/pihole setpassword < /dev/null"
    assert_failure 1
    assert_output --partial "Your password has not been changed"
    assert_file_not_exists "${BATS_TEST_TMPDIR}/config"
}

@test "pihole setpassword removes the password for a blank line or an empty argument" {
    run bash -c "echo | bash /opt/pihole/pihole setpassword"
    assert_success
    assert_output --partial "Password Removed"
    run bash -c "bash /opt/pihole/pihole setpassword '' < /dev/null"
    assert_success
    assert_output --partial "Password Removed"
    run cat "${BATS_TEST_TMPDIR}/config"
    assert_output "webserver.api.password=<>
webserver.api.password=<>"
}

@test "pihole setpassword keeps spaces at the start and end of the password" {
    run bash -c "printf ' pass word \n pass word \n' | bash /opt/pihole/pihole setpassword"
    assert_success
    run cat "${BATS_TEST_TMPDIR}/config"
    assert_output "webserver.api.password=< pass word >"
}

@test "pihole shows the help instead of running a command called with -h or --help" {
    local cmd opt
    for cmd in setpassword flush networkflush repair updatePihole uninstall; do
        for opt in -h --help; do
            run bash /opt/pihole/pihole "${cmd}" "${opt}"
            assert_success
            assert_line "Usage: pihole [options]"
        done
    done
    assert_file_not_exists "${BATS_TEST_TMPDIR}/config"
    assert_file_not_exists "${BATS_TEST_TMPDIR}/requests"
}

@test "pihole logging off flushes the logs before it changes the setting" {
    sed -n '/^piholeLogging() {$/,/^}$/p' /opt/pihole/pihole > "${BATS_TEST_TMPDIR}/logging.sh"
    # shellcheck disable=SC2016 # Expanded when the stub runs
    printf '#!/bin/sh\necho "flush $*"\n' > "${BATS_TEST_TMPDIR}/shim/pihole"
    chmod 755 "${BATS_TEST_TMPDIR}/shim/pihole"
    run bash -c "
        PI_HOLE_BIN_DIR='${BATS_TEST_TMPDIR}/shim'
        setFTLConfigValue() { echo \"set \$*\"; }
        source '${BATS_TEST_TMPDIR}/logging.sh'
        piholeLogging logging off
    "
    assert_success
    assert_line --index 0 "flush -f"
    assert_line --index 1 "set dns.queryLogging false"
}

@test "The login stops with the reason when another password would not help" {
    export LOGIN="${SEATS_EXCEEDED}"

    run timeout 20 bash /opt/pihole/pihole disable 5m
    assert_failure 1
    assert_output "Error: API seats exceeded"
}

# Run statusFunc() without the checks of the service and its ports
run_status() {
    sed -n '/^statusFunc() {$/,/^}$/p' /opt/pihole/pihole > "${BATS_TEST_TMPDIR}/status.sh"
    run timeout 20 bash -c "
        source /opt/pihole/utils.sh
        source /opt/pihole/api.sh
        getFTLPID() { echo 1; }
        analyze_ports() { :; }
        source '${BATS_TEST_TMPDIR}/status.sh'
        statusFunc
    "
}

@test "pihole status does not ask for a password when the login is refused" {
    [[ -e /etc/pihole/pihole.toml ]] || touch /etc/pihole/pihole.toml "${BATS_TEST_TMPDIR}/created"

    export LOGIN="${SEATS_EXCEEDED}"
    run_status
    [[ ! -e "${BATS_TEST_TMPDIR}/created" ]] || rm -f /etc/pihole/pihole.toml
    assert_success
    assert_line --partial "Pi-hole blocking is enabled"

    # The state comes from the API if the login works
    export LOGIN="${LOGGED_IN}"
    run_status
    assert_success
    assert_line --partial "Pi-hole blocking is disabled"
}

@test "pihole status does not guess when neither the API nor the configuration can be read" {
    export LOGIN="${SEATS_EXCEEDED}"
    if [[ -e /etc/pihole/pihole.toml ]]; then
        mv /etc/pihole/pihole.toml "${BATS_TEST_TMPDIR}/pihole.toml"
    fi
    run_status
    if [[ -e "${BATS_TEST_TMPDIR}/pihole.toml" ]]; then
        mv "${BATS_TEST_TMPDIR}/pihole.toml" /etc/pihole/pihole.toml
    fi
    assert_success
    assert_line --partial "Blocking status is unknown"
    refute_line --partial "Pi-hole blocking is"
}

@test "Requests to the API never use a proxy" {
    export LOGIN="${LOGGED_IN}"
    run bash /opt/pihole/pihole disable
    assert_success
    run bash /opt/pihole/pihole api stats/summary
    assert_success

    run grep -c -- "--noproxy \*" "${BATS_TEST_TMPDIR}/requests"
    assert_output "$(wc -l < "${BATS_TEST_TMPDIR}/requests")"
}

@test "pihole api and pihole networkflush return the result" {
    export LOGIN="${LOGGED_IN}"
    run bash /opt/pihole/pihole api stats/summary
    assert_success
    STATUS=404 run bash /opt/pihole/pihole api missing
    assert_failure 1

    export LOGIN="${SEATS_EXCEEDED}"
    run bash /opt/pihole/pihole networkflush
    assert_failure 1
}
