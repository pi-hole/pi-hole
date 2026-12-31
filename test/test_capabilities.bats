#!/usr/bin/env bats
# pihole-FTL gets its capabilities from the service starting it. File
# capabilities on the binary would apply to every local user who runs it.

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'bats_helper.bash'

FTL_BIN="/usr/bin/pihole-FTL"
SYSV_SCRIPT="/etc/.pihole/advanced/Templates/pihole-FTL.service"
SYSTEMD_UNIT="/etc/.pihole/advanced/Templates/pihole-FTL.systemd"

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
    # shellcheck disable=SC2016 # USER is expanded when the stub runs
    printf '#!/bin/sh\nid -un > /tmp/pihole-FTL-stub.out\ngrep ^CapAmb /proc/self/status >> /tmp/pihole-FTL-stub.out\necho "USER=$USER" >> /tmp/pihole-FTL-stub.out\n' > "${FTL_BIN}"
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

    # Like in an LXC container, started from a root shell
    export USER=root
    run setpriv --bounding-set -sys_time -- sh "${SYSV_SCRIPT}" start
    assert_success
    run cat /tmp/pihole-FTL-stub.out
    assert_line --index 0 "pihole"
    # CAP_CHOWN, CAP_NET_BIND_SERVICE, CAP_NET_ADMIN, CAP_NET_RAW and CAP_SYS_NICE
    assert_line --index 1 --regexp "^CapAmb:[[:space:]]+0000000000803401$"
    # The pihole command run by FTL accepts this user
    assert_line --index 2 "USER=pihole"
}

# The OpenRC script only defines variables and functions, start_pre is run by OpenRC
openrc_script() {
    run setpriv --bounding-set "${1}" -- sh -c "
        RC_SVCNAME=pihole-FTL
        PI_HOLE_SCRIPT_DIR='${BATS_TEST_TMPDIR}'
        eerror() { echo \"\$*\"; }
        echo 'echo prestart' > '${BATS_TEST_TMPDIR}/pihole-FTL-prestart.sh'
        . /etc/.pihole/advanced/Templates/pihole-FTL.openrc
        echo \"\${capabilities}\"
        start_pre
    "
}

@test "OpenRC service does not ask for CAP_SYS_TIME where it cannot be granted" {
    openrc_script -sys_time
    assert_success
    assert_line --index 0 "^CAP_NET_BIND_SERVICE,^CAP_NET_RAW,^CAP_NET_ADMIN,^CAP_SYS_NICE,^CAP_CHOWN"
    assert_line --index 1 "prestart"
}

@test "OpenRC service does not start pihole-FTL without a capability it needs" {
    openrc_script -net_raw,-sys_nice
    assert_failure
    assert_output --partial "these capabilities cannot be granted on this system: CAP_NET_RAW CAP_SYS_NICE"
    refute_line "prestart"
}

@test "SysV service does not start pihole-FTL without a capability it needs" {
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-prestart.sh /opt/pihole/pihole-FTL-prestart.sh
    install -T -m 0755 /etc/.pihole/advanced/Templates/pihole-FTL-poststop.sh /opt/pihole/pihole-FTL-poststop.sh

    run setpriv --bounding-set -net_raw,-sys_nice -- sh "${SYSV_SCRIPT}" start
    assert_failure
    assert_output --partial "these capabilities cannot be granted on this system: CAP_NET_RAW CAP_SYS_NICE"
    # The installer only shows what is written to stderr
    run setpriv --bounding-set -net_raw,-sys_nice -- sh -c "sh '${SYSV_SCRIPT}' start 2>&1 >/dev/null"
    assert_output --partial "CAP_NET_RAW CAP_SYS_NICE"
    run test -e /tmp/pihole-FTL-stub.out
    assert_failure
}

@test "systemd unit allows the packet sockets of the cluster and a 64-bit binary on a 32-bit OS" {
    run grep "^RestrictAddressFamilies=" "${SYSTEMD_UNIT}"
    assert_output --regexp "[= ]AF_PACKET( |$)"

    run grep "^SystemCallArchitectures=" "${SYSTEMD_UNIT}"
    assert_output ""
}
