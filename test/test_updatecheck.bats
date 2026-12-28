#!/usr/bin/env bats
# Tests for updatecheck.sh

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

setup_file() {
    # Install the required dependencies (updatecheck.sh needs jq)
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
    # updatecheck.sh always writes /etc/pihole/versions, keep the existing one
    mkdir -p /etc/pihole /etc/.pihole
    if [[ -f /etc/pihole/versions ]]; then
        mv /etc/pihole/versions "${BATS_TEST_TMPDIR}/versions.orig"
    fi

    mkdir -p "${BATS_TEST_TMPDIR}/shim"

    # Local git information and remote lookups. Remote tag lookups for the
    # repository named in ${FAIL_REMOTE} fail.
    cat > "${BATS_TEST_TMPDIR}/shim/git" <<'EOF'
#!/bin/sh
case "$1" in
    rev-parse) if [ "$2" = "--abbrev-ref" ]; then echo master; else echo abcdef12; fi ;;
    describe)  echo v1.2.3 ;;
    ls-remote) case "$2" in *"/${FAIL_REMOTE:-none}") exit 128 ;; esac
               echo "0123456789abcdef refs/tags/$4" ;;
esac
EOF

    cat > "${BATS_TEST_TMPDIR}/shim/curl" <<'EOF'
#!/bin/sh
case "$*" in
    */repos/pi-hole/FTL/*) echo '{"tag_name":"v6.9"}' ;;
    */repos/pi-hole/web/*) echo '{"tag_name":"v7.8"}' ;;
    *)                     echo '{"tag_name":"v5.4"}' ;;
esac
EOF

    cat > "${BATS_TEST_TMPDIR}/shim/pihole-FTL" <<'EOF'
#!/bin/sh
case "$1" in
    version) echo v6.1 ;;
    branch)  echo master ;;
    --hash)  echo 1a2b3c4d ;;
    --config) case "$3" in webserver.paths.webroot) echo /etc/.pihole ;; esac ;;
esac
EOF

    # As root, updatecheck.sh hands over to the pihole user. Report a regular user id
    # so that it runs here directly.
    cat > "${BATS_TEST_TMPDIR}/shim/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then
    echo 1000
else
    exec /usr/bin/id "$@"
fi
EOF
    chmod +x "${BATS_TEST_TMPDIR}"/shim/*
}

teardown() {
    rm -f /etc/pihole/versions /pihole.docker.tag
    if [[ -f "${BATS_TEST_TMPDIR}/versions.orig" ]]; then
        mv "${BATS_TEST_TMPDIR}/versions.orig" /etc/pihole/versions
    fi
}

@test "updatecheck.sh writes the local and the remote versions" {
    PATH="${BATS_TEST_TMPDIR}/shim:${PATH}" run /opt/pihole/updatecheck.sh
    assert_success

    assert_file_contains /etc/pihole/versions "^CORE_VERSION=v1.2.3$"
    assert_file_contains /etc/pihole/versions "^CORE_BRANCH=master$"
    assert_file_contains /etc/pihole/versions "^CORE_HASH=abcdef12$"
    assert_file_contains /etc/pihole/versions "^GITHUB_CORE_VERSION=v5.4$"
    assert_file_contains /etc/pihole/versions "^GITHUB_CORE_HASH=01234567$"
    assert_file_contains /etc/pihole/versions "^GITHUB_WEB_VERSION=v7.8$"
    assert_file_contains /etc/pihole/versions "^GITHUB_WEB_HASH=01234567$"
    assert_file_contains /etc/pihole/versions "^FTL_VERSION=v6.1$"
    assert_file_contains /etc/pihole/versions "^FTL_BRANCH=master$"
    assert_file_contains /etc/pihole/versions "^FTL_HASH=1a2b3c4d$"
    assert_file_contains /etc/pihole/versions "^GITHUB_FTL_VERSION=v6.9$"
    assert_file_contains /etc/pihole/versions "^GITHUB_FTL_HASH=01234567$"
}

@test "updatecheck.sh keeps the order of the keys in the versions file" {
    PATH="${BATS_TEST_TMPDIR}/shim:${PATH}" run /opt/pihole/updatecheck.sh
    assert_success

    run cut -d= -f1 /etc/pihole/versions
    assert_output "CORE_VERSION
CORE_BRANCH
CORE_HASH
GITHUB_CORE_VERSION
GITHUB_CORE_HASH
WEB_VERSION
WEB_BRANCH
WEB_HASH
GITHUB_WEB_VERSION
GITHUB_WEB_HASH
FTL_VERSION
FTL_BRANCH
FTL_HASH
GITHUB_FTL_VERSION
GITHUB_FTL_HASH"
}

@test "updatecheck.sh writes null for a remote hash that cannot be looked up" {
    FAIL_REMOTE=web PATH="${BATS_TEST_TMPDIR}/shim:${PATH}" run /opt/pihole/updatecheck.sh
    assert_success

    assert_file_contains /etc/pihole/versions "^GITHUB_WEB_HASH=null$"
    assert_file_contains /etc/pihole/versions "^GITHUB_CORE_HASH=01234567$"
    assert_file_contains /etc/pihole/versions "^GITHUB_FTL_HASH=01234567$"
}

@test "updatecheck.sh writes a beta Docker tag without a remote version" {
    echo beta-v7 > /pihole.docker.tag

    PATH="${BATS_TEST_TMPDIR}/shim:${PATH}" run /opt/pihole/updatecheck.sh
    assert_success

    assert_file_contains /etc/pihole/versions "^DOCKER_VERSION=beta-v7$"
    assert_file_contains /etc/pihole/versions "^GITHUB_DOCKER_VERSION=null$"
}

@test "updatecheck.sh retries a remote version lookup that failed while running concurrently" {
    mkdir -p "${BATS_TEST_TMPDIR}/retry"

    cat > "${BATS_TEST_TMPDIR}/shim/curl" <<'EOF'
#!/bin/sh
case "$*" in
    */repos/pi-hole/pi-hole/*) repo=pi-hole ;;
    */repos/pi-hole/web/*) repo=web ;;
    */repos/pi-hole/FTL/*) repo=FTL ;;
    *) exit 1 ;;
esac

# Fail the first call for each repository, like a burst of concurrent HTTPS
# requests on a slow device, and answer the sequential retry.
marker="${RETRY_DIR}/${repo}"
if ( set -C; : > "${marker}" ) 2>/dev/null; then
    exit 55
fi

case "${repo}" in
    FTL) echo '{"tag_name":"v6.9"}' ;;
    web) echo '{"tag_name":"v7.8"}' ;;
    *)   echo '{"tag_name":"v5.4"}' ;;
esac
EOF
    chmod +x "${BATS_TEST_TMPDIR}/shim/curl"

    RETRY_DIR="${BATS_TEST_TMPDIR}/retry" PATH="${BATS_TEST_TMPDIR}/shim:${PATH}" run /opt/pihole/updatecheck.sh
    assert_success

    assert_file_contains /etc/pihole/versions "^GITHUB_CORE_VERSION=v5.4$"
    assert_file_contains /etc/pihole/versions "^GITHUB_WEB_VERSION=v7.8$"
    assert_file_contains /etc/pihole/versions "^GITHUB_FTL_VERSION=v6.9$"
}
