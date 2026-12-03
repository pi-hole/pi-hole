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
    printf '#!/bin/sh\nid -un > /tmp/pihole-FTL-stub.out\n' > "${FTL_BIN}"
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
