#!/usr/bin/env bats
# Tests for update.sh

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

# The block of update.sh main() that runs the installer in repair mode. It is
# extracted and run on its own, against a fake installer, followed by a marker
# that is only printed when the block did not exit.
update_repair_block() {
    local installer_exit="${1}"
    mkdir -p "${BATS_TEST_TMPDIR}/files/automated install"
    printf '#!/usr/bin/env bash\nexit %s\n' "${installer_exit}" > "${BATS_TEST_TMPDIR}/files/automated install/basic-install.sh"
    chmod +x "${BATS_TEST_TMPDIR}/files/automated install/basic-install.sh"

    sed -n '/^    if \[\[ "\${FTL_update}" == true || "\${core_update}" == true \]\]; then$/,/^    fi$/p' /opt/pihole/update.sh > "${BATS_TEST_TMPDIR}/repair-block.sh"

    run bash -c "
        PI_HOLE_FILES_DIR='${BATS_TEST_TMPDIR}/files'
        basicError='INSTALLER FAILED'
        FTL_update=false
        core_update=true
        source '${BATS_TEST_TMPDIR}/repair-block.sh'
        echo CONTINUED
    "
}

@test "update.sh carries on after a successful repair run" {
    update_repair_block 0
    assert_success
    assert_output "CONTINUED"
}

@test "update.sh stops with an error when the repair run fails" {
    update_repair_block 1
    assert_failure 1
    assert_output "INSTALLER FAILED"
}
