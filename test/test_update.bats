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

@test "pihole -up reports installer failures and only refreshes versions once" {
    # Exercise the CLI and update.sh together without touching installed files.
    local dir="${BATS_TEST_TMPDIR}"
    sed -n '/^updatePiholeFunc() {$/,/^}$/p' /opt/pihole/pihole > "${dir}/cli.sh"
    cat > "${dir}/update.sh" <<'SH'
#!/usr/bin/env bash
set -e
PI_HOLE_FILES_DIR=${BATS_TEST_TMPDIR}
package_manager_detect() { :; }
build_dependency_package() { :; }
install_dependent_packages() { :; }
is_repo() { :; }
is_web_interface_repo() { :; }
GitCheckUpdateAvail() { return 1; }
get_binary_name() { echo pihole-FTL; }
FTLcheckUpdate() { return 0; }
SH
    sed -n '/^main() {$/,$p' /opt/pihole/update.sh |
        sed "s|/opt/pihole/updatecheck.sh|${dir}/updatecheck.sh|" >> "${dir}/update.sh"
    mkdir "${dir}/automated install"
    printf '#!/bin/sh\necho installer\n' > "${dir}/automated install/basic-install.sh"
    printf '#!/bin/sh\necho duplicate\n' > "${dir}/updatecheck.sh"
    chmod +x "${dir}/update.sh" "${dir}/updatecheck.sh" "${dir}/automated install/basic-install.sh"

    export PI_HOLE_SCRIPT_DIR="${dir}"
    run bash "${dir}/update.sh"
    assert_success
    assert_line "installer"
    refute_line "duplicate"

    echo "exit 1" >> "${dir}/automated install/basic-install.sh"
    run bash -c 'source "${PI_HOLE_SCRIPT_DIR}/cli.sh"; updatePiholeFunc -up'
    assert_failure 1
    assert_output --partial "Unable to complete update"
}
