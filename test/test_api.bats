#!/usr/bin/env bats
# Tests for the authentication of api.sh

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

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

    # The API of FTL: it asks for a password, and answers a login with
    # ${CURL_AUTH_RESPONSE}. The body of every login is kept.
    cat > "${BATS_TEST_TMPDIR}/shim/pihole-FTL" <<'EOF'
#!/bin/sh
case "$3" in
    dns.port) printf '53\n' ;;
esac
EOF
    cat > "${BATS_TEST_TMPDIR}/shim/dig" <<'EOF'
#!/bin/sh
printf '"http://localhost:80/api/"\n'
EOF
    cat > "${BATS_TEST_TMPDIR}/shim/curl" <<EOF
#!/bin/sh
case "\$*" in
    *"-X POST"*)
        cat > "${BATS_TEST_TMPDIR}/request.json"
        echo "login" >> "${BATS_TEST_TMPDIR}/logins"
        printf '%s\n' "\${CURL_AUTH_RESPONSE}"
        ;;
    *">>"*) printf '{"session":{"valid":false,"totp":false}}>>401' ;;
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

@test "api.sh sends a password with quotes and backslashes as valid JSON" {
    printf '%s' 'a"b\c' > /etc/pihole/cli_pw
    export CURL_AUTH_RESPONSE='{"session":{"valid":true,"sid":"abc"}}'

    run bash -c "source /opt/pihole/api.sh; LoginAPI; echo \"SID=\${SID}\""
    assert_success
    assert_output --partial "SID=abc"

    # The request is valid JSON and has the password as it was
    run jq -r '.password' "${BATS_TEST_TMPDIR}/request.json"
    assert_success
    assert_output 'a"b\c'
}

@test "api.sh sends the second factor as a number, or as null when it is not one" {
    export CURL_AUTH_RESPONSE='{"session":{"valid":true,"sid":"abc"}}'
    local totp
    for totp in 123456 012345; do
        run bash -c "source /opt/pihole/api.sh; API_URL=http://localhost:80/api/; password=pw; totp=${totp}; Authentication"
        assert_success
        # A number without the leading zero, which is what FTL compares
        run jq -c '.totp' "${BATS_TEST_TMPDIR}/request.json"
        assert_output "$((10#${totp}))"
    done

    run bash -c "source /opt/pihole/api.sh; API_URL=http://localhost:80/api/; password=pw; totp='12 \"x'; Authentication"
    assert_success
    run jq -c '.totp' "${BATS_TEST_TMPDIR}/request.json"
    assert_output "null"

    run bash -c "source /opt/pihole/api.sh; API_URL=http://localhost:80/api/; password=pw; Authentication"
    run jq -c '.totp' "${BATS_TEST_TMPDIR}/request.json"
    assert_output "null"
}

@test "api.sh gives up when the login fails and there is no terminal to ask for the password" {
    export CURL_AUTH_RESPONSE='{"session":{"valid":false,"sid":null,"message":"wrong"}}'

    # Without the fix this never ends, so it is stopped by timeout (status 124)
    run timeout 20 bash -c "source /opt/pihole/api.sh; LoginAPI < /dev/null"
    assert_failure 1
    assert_output --partial "no terminal to ask for the password"

    # It tried once, and not again and again
    assert_equal "$(wc -l < "${BATS_TEST_TMPDIR}/logins")" 1
}
