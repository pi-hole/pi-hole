#!/usr/bin/env bats
# pihole-FTL gets its capabilities from the service starting it. File
# capabilities on the binary would apply to every local user who runs it.

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'bats_helper.bash'

FTL_BIN="/usr/bin/pihole-FTL"
SYSV_SCRIPT="/etc/.pihole/advanced/Templates/pihole-FTL.service"

setup_file() {
    # The dependency package provides setcap and getcap
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
        create_pihole_user
    "
    assert_success
}

setup() {
    # Stand in for the real binary, recording who runs it
    if [[ -e "${FTL_BIN}" ]]; then
        mv "${FTL_BIN}" "${BATS_TEST_TMPDIR}/pihole-FTL.orig"
    fi
    printf '#!/bin/sh\nid -un > /tmp/pihole-FTL-stub.out\ngrep ^CapAmb /proc/self/status >> /tmp/pihole-FTL-stub.out\n' > "${FTL_BIN}"
    chmod 0755 "${FTL_BIN}"
}

teardown() {
    rm -f "${FTL_BIN}" /tmp/pihole-FTL-stub.out /run/pihole-FTL.pid
    if [[ -e "${BATS_TEST_TMPDIR}/pihole-FTL.orig" ]]; then
        mv "${BATS_TEST_TMPDIR}/pihole-FTL.orig" "${FTL_BIN}"
    fi
}

@test "installConfigs removes file capabilities from pihole-FTL" {
    setcap CAP_NET_BIND_SERVICE,CAP_NET_RAW,CAP_NET_ADMIN,CAP_SYS_NICE,CAP_CHOWN,CAP_SYS_TIME+eip "${FTL_BIN}"

    run bash -c "
        source /opt/pihole/basic-install.sh
        installConfigs
    "
    assert_success

    run getcap "${FTL_BIN}"
    assert_output ""
}

@test "SysV service starts pihole-FTL without setting file capabilities" {
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/pihole-FTL-prestart.sh
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/pihole-FTL-poststop.sh

    run sh "${SYSV_SCRIPT}" start
    assert_success
    run cat /tmp/pihole-FTL-stub.out
    assert_success

    run getcap "${FTL_BIN}"
    assert_output ""
}

@test "SysV service starts pihole-FTL as pihole without CAP_SYS_TIME where it cannot be granted" {
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/pihole-FTL-prestart.sh
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/pihole-FTL-poststop.sh

    # Like in an LXC container
    run setpriv --bounding-set -sys_time -- sh "${SYSV_SCRIPT}" start
    assert_success
    run cat /tmp/pihole-FTL-stub.out
    assert_line --index 0 "pihole"
    # CAP_CHOWN, CAP_NET_BIND_SERVICE, CAP_NET_ADMIN, CAP_NET_RAW and CAP_SYS_NICE
    assert_line --index 1 --regexp "^CapAmb:[[:space:]]+0000000000803401$"
}

@test "SysV service does not start pihole-FTL without a capability it needs" {
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/pihole-FTL-prestart.sh
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/pihole-FTL-poststop.sh

    run setpriv --bounding-set -net_raw,-sys_nice -- sh "${SYSV_SCRIPT}" start
    assert_failure
    assert_output --partial "these capabilities cannot be granted on this system: CAP_NET_RAW CAP_SYS_NICE"
    run test -e /tmp/pihole-FTL-stub.out
    assert_failure
}
