#!/usr/bin/env bats
# Gravity tests

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

FTL_BRANCH="development"

TICK="[✓]"
CROSS="[✗]"
INFO="[i]"

# Depending on the curl version, a specific error messages can be returned in case of failure
curlVersion=$(curl --version | awk '{print $2;exit}')

# Compare dotted versions semantically
version_ge() {
    [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

if version_ge "${curlVersion}" "8.21.0"; then
    curl821=true
elif version_ge "${curlVersion}" "7.75.0"; then
    curl775=true
fi

# ETags are supported as of curl 7.68.0. Gravity saves them to a separate file, so the
# --etag-save/--etag-compare bug fixed in curl 7.70.0 (https://github.com/curl/curl/pull/5180) does not apply
if version_ge "${curlVersion}" "7.68.0"; then
    curl_etag_support=true
fi

setup_file() {
    # Install required dependencies and create pihole user
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
        create_pihole_user
    "
    assert_success

    # Install pihole-FTL binary
    echo "${FTL_BRANCH}" > /etc/pihole/ftlbranch
    run bash -c "
        source /opt/pihole/basic-install.sh
        funcOutput=\$(get_binary_name)
        binary=\"pihole-FTL\${funcOutput##*pihole-FTL}\"
        theRest=\"\${funcOutput%pihole-FTL*}\"
        FTLdetect \"\${binary}\" \"\${theRest}\"
    "
    assert_success
}

teardown() {
    # Remove gravity database after each test
    rm -f /etc/pihole/gravity.db
}

@test "Gravity creates new database on first run" {
    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    assert_line --partial "${INFO} No source list found, or it is empty"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity keeps the live database when reading the enabled lists fails" {
    /opt/pihole/gravity.sh --newdb
    /opt/pihole/gravity.sh --addadlist 'file:///etc/pihole/read-test.txt'
    command pihole-FTL sqlite3 /etc/pihole/gravity.db "INSERT INTO gravity VALUES ('keep.example.com', 1);"

    run bash -c '
        pihole-FTL() {
            if [[ "$1" == sqlite3 && "$*" == *"FROM vw_adlist;"* ]]; then return 1; fi
            command pihole-FTL "$@"
        }
        export -f pihole-FTL
        pihole -g
    '
    assert_failure
    assert_line --partial "Unable to read enabled lists"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db 'SELECT domain FROM gravity;'
    assert_output "keep.example.com"
}

@test "Recovery ignores the domains a deleted list leaves in gravity and antigravity" {
    # FTL keeps them until the next gravity run rebuilds both tables
    run bash -c "
        pihole -g > /dev/null &&
        pihole-FTL sqlite3 -ni /etc/pihole/gravity.db \"PRAGMA foreign_keys = OFF; INSERT INTO gravity (domain, adlist_id) VALUES ('orphan.example', 999); INSERT INTO antigravity (domain, adlist_id) VALUES ('orphan.example', 999);\" &&
        pihole -g -r recover
    "
    assert_success
    assert_line --partial "${TICK} Checking foreign keys of existing gravity database (this can take a while) - no errors found"
}

@test "Recovery still reports foreign key violations in other tables" {
    run bash -c "
        pihole -g > /dev/null &&
        pihole-FTL sqlite3 -ni /etc/pihole/gravity.db \"PRAGMA foreign_keys = OFF; INSERT INTO domainlist_by_group (domainlist_id, group_id) VALUES (999, 0);\" &&
        pihole -g -r recover
    "
    assert_line --partial "${CROSS} Checking foreign keys of existing gravity database (this can take a while) - errors found:"
    assert_line --partial "  - domainlist_by_group|"
}

@test "Default adlist is successfully added to gravity database" {
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"

    refute_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --regexp "Number of gravity domains: [[:digit:]]+ \([[:digit:]]+ unique domains\)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"

    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
    if [ "${curl_etag_support}" = true ]; then
        assert_line --partial "${TICK} Status: No changes detected"
    else
        assert_line --partial "${TICK} Status: Retrieval successful"
    fi
    assert_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"

    refute_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --regexp "Number of gravity domains: [[:digit:]]+ \([[:digit:]]+ unique domains\)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"

}

# Run gravity with a remote list, a stub replaces the download
gravity_with_curl_stub() {
    # Expanded in the child shell
    # shellcheck disable=SC2016
    env LIST="${1}" STUB="${2}" bash -c '
        dig() { echo 192.0.2.1; }
        curl() {
            [[ "$1" == "--connect-timeout" ]] || { command curl "$@"; return; }
            local output="${*: -1}"
            eval "${STUB}"
        }
        export -f dig curl
        pihole -g
    '
}

@test "Gravity downloads the full list when the cached copy is empty" {
    local list=/etc/pihole/listsCache/list.1.cache.example.com.domains
    /opt/pihole/gravity.sh --newdb
    /opt/pihole/gravity.sh --addadlist 'https://cache.example.com/list'
    mkdir -p /etc/pihole/listsCache
    : > "${list}"
    echo '"old"' > "${list}.etag"
    chown -R pihole:pihole /etc/pihole/listsCache

    # shellcheck disable=SC2016
    run gravity_with_curl_stub "${list}" '
        if [[ " $* " == *" --etag-compare "* || " $* " == *" -z "* ]]; then echo "304;"; return; fi
        echo full.example.com > "${output}"
        echo "200;"
    '
    assert_success
    assert_line --partial "Retrieval successful"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db 'SELECT domain FROM gravity;'
    assert_output "full.example.com"
}

@test "Local adlist is successfully added to gravity database" {
    run bash -c "
        echo -e 'badsite.com\nadsite.com\n||subdomain.domain.tld^\nstrange..domain..com' > /etc/pihole/localAdlist.txt
    "
    assert_success

    run bash -c "
        cat /etc/pihole/localAdlist.txt
    "
    assert_line --partial "badsite.com"
    assert_line --partial "adsite.com"
    assert_line --partial "||subdomain.domain.tld^"
    assert_line --partial "strange..domain..com"
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "file:///etc/pihole/localAdlist.txt"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Using local file /etc/pihole/localAdlist.txt"
    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --partial "${TICK} Parsed 2 exact domains and 1 ABP-style domains (blocking, ignored 1 non-domain entries)"
    refute_output --partial "strange..domain..com"

    assert_line --partial "${INFO} Number of gravity domains: 3 (3 unique domains)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"
}

@test "Gravity stops on a list parser failure and keeps the current database" {
    run bash -c '
        echo "keep.example" > /etc/pihole/localAdlist.txt
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "file:///etc/pihole/localAdlist.txt"
        pihole -g > /dev/null

        real_ftl=$(command -v pihole-FTL)
        shimdir=$(mktemp -d)
        printf "%s\n" \
            "#!/bin/bash" \
            "if [[ \"\${2:-}\" == parseList ]]; then exit 42; fi" \
            "exec \"${real_ftl}\" \"\$@\"" \
            > "${shimdir}/pihole-FTL"
        chmod 755 "${shimdir}" "${shimdir}/pihole-FTL"

        PATH="${shimdir}:${PATH}" pihole -g
        status=$?
        rm -rf "${shimdir}"
        exit "${status}"
    '

    assert_failure 1
    assert_line --partial "${CROSS} Unable to parse list /etc/pihole/listsCache/"
    refute_line --partial "${TICK} Done."
    assert_file_not_exists /etc/pihole/gravity.db_temp

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_success
    assert_output "keep.example"
}

@test "Gravity fails to download invalid protocol" {
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "dadfasdfsdafsf.com"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${CROSS} Status: Invalid protocol specified. Ignoring list."
    assert_line --partial "Ensure your URL starts with a valid protocol like http:// , https:// or file:// ."
    assert_line --partial "${CROSS} Status: Invalid protocol specified. Ignoring list."
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download invalid target" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist '<script>alert(0)</script>'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: <script>alert(0)</script>"
    assert_line --partial "${CROSS} Invalid Target"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity ignores a list whose type is not a number" {
    rm -f /tmp/pwned
    run bash -c "
        echo 'valid.example.com' > /etc/pihole/numericTypeList.txt
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///etc/pihole/numericTypeList.txt' 'file:///etc/pihole/textTypeList.txt'
    "
    assert_success
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "UPDATE adlist SET type = 'a[\$(touch /tmp/pwned)]' WHERE address = 'file:///etc/pihole/textTypeList.txt';"
    assert_success

    run bash -c "
        pihole -g
    "
    assert_success
    assert_file_not_exists /tmp/pwned
    assert_line --partial "${CROSS} Invalid list ID or type, ignoring file:///etc/pihole/textTypeList.txt"
    refute_line --partial "Target: file:///etc/pihole/textTypeList.txt"
    assert_line --partial "${INFO} Target: file:///etc/pihole/numericTypeList.txt"
    assert_line --partial "${INFO} Number of gravity domains: 1 (1 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download non-resolvable host" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://raw.githubusercontent.df'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://raw.githubusercontent.df"
    if [ "${curl775}" = true ] || [ "${curl821}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=6 Msg: Could not resolve host: raw.githubusercontent.df"
    else
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=6 Msg: No message available. Non supported curl version.)"
    fi

    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download without host part in URL" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://"
    assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=3 Msg:"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-existing host (URL)" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://localhost:81/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://localhost:81/list"
    if [ "${curl821}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: Failed to connect to localhost:81"
    elif [ "${curl775}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: Failed to connect to localhost port 81"
    else
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: No message available. Non supported curl version.)"
    fi

    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-existing host (IP)" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://10.0.0.1/list"
    assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=28 Msg:"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-SSL host for HTTPS URL" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://localhost/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://localhost/list"
    assert_line --partial "${CROSS} Status: Retrieval failed"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity fails to read file not accessible by pihole user I" {
    assert_file_exists /etc/shadow

    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: file:///etc/shadow"
    assert_line --partial "${CROSS} Cannot read file (current user 'pihole' lacks read permission)"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity fails to read file not accessible by pihole user II" {
    assert_file_exists /etc/shadow

    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:/./etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: file:/./etc/shadow"
    assert_line --partial "${CROSS} Cannot read file (current user 'pihole' lacks read permission)"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity reads local file the pihole user was checked against" {
    assert_file_exists /etc/shadow

    run bash -c "
        mkdir -p /lf/a/b /lf/etc
        ln -s /lf/a/b /lf/l
        echo 'decoy.example.com' >/lf/etc/shadow
        chmod 644 /lf/etc/shadow
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///lf/l/../../etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Using local file /lf/l/../../etc/shadow"
    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --partial "${TICK} Parsed 1 exact domains and 0 ABP-style domains (blocking, ignored 0 non-domain entries)"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 1 (1 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity keeps list changes made while it runs" {
    # The second run waits for the connect timeout of its download, the lists are changed meanwhile
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO domainlist (type, domain) VALUES (1, 'removed.during.gravity'); UPDATE adlist SET number = 42, status = 0;\"
        pihole -g >/tmp/gravity.out 2>&1 &
        for i in \$(seq 1 100); do grep -q 'Target: http://10.0.0.1/list' /tmp/gravity.out && break; sleep 0.1; done
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO domainlist (type, domain) VALUES (1, 'added.during.gravity'); DELETE FROM domainlist WHERE domain = 'removed.during.gravity'; INSERT INTO [group] (name) VALUES ('added during gravity'); UPDATE adlist SET comment = 'changed during gravity';\"
        wait
        cat /tmp/gravity.out
        rm -f /tmp/gravity.out
    "
    assert_success
    assert_line --partial "${TICK} Done."
    refute_line --partial "Unable to take over list changes"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM domainlist JOIN domainlist_by_group ON domainlist_id = id;"
    assert_output "added.during.gravity"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT name FROM [group] WHERE id > 0;"
    assert_output "added during gravity"

    # The comment is taken over, number and status are what this run found
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT comment, number, status FROM adlist;"
    assert_output "changed during gravity|0|4"
}

@test "Gravity leaves the database FTL has open unchanged when swapping" {
    # Keep the old database open on fd 8 like FTL does and compare its content after the swap
    run bash -c "
        rm -rf /etc/pihole/gravity_backups
        /opt/pihole/gravity.sh --newdb
        pihole -g >/dev/null
        before=\$(sha256sum < /etc/pihole/gravity.db)
        exec 8</etc/pihole/gravity.db
        pihole -g
        after=\$(sha256sum <&8)
        [[ \"\${before}\" == \"\${after}\" ]] || echo 'Open database was modified'
    "
    assert_success
    assert_line --partial "${TICK} The old database remains available"
    refute_line --partial "Open database was modified"
    refute_line --partial "Unable to"

    run pihole-FTL sqlite3 /etc/pihole/gravity_old.db "SELECT name FROM sqlite_master WHERE name = 'gravity';"
    assert_output "gravity"

    run pihole-FTL sqlite3 /etc/pihole/gravity_backups/gravity.db.1 "SELECT name FROM sqlite_master WHERE name IN ('gravity', 'antigravity', 'adlist');"
    assert_output "adlist"
    assert_file_not_exists /etc/pihole/gravity_backups/gravity.db.new
}

@test "Gravity keeps the old tables and takes over late changes even with little space" {
    # Report no room for a full backup. Make an edit as the small backup is published.
    # shellcheck disable=SC2016 # Expand the function arguments inside the child shell.
    run env EDIT="INSERT INTO domainlist (type, domain) VALUES (1, 'late.example.test');" bash -c '
        cd /etc/pihole || exit 1
        rm -rf gravity_backups
        pihole -g >/dev/null
        stat() {
            if [[ "$1" == "-f" ]]; then echo 0; else command stat "$@"; fi
        }
        mv() {
            command mv "$@" || return 1
            if [[ "$2" == */gravity_backups/gravity.db.1 ]]; then
                pihole-FTL sqlite3 /etc/pihole/gravity.db "$EDIT"
            fi
        }
        export -f stat mv
        exec 8<gravity.db
        /opt/pihole/gravity.sh
        cat <&8 > "$1"
    ' _ "${BATS_TEST_TMPDIR}/old.db"
    assert_success
    assert_line --partial "${TICK} Done."
    refute_line --partial "Unable to"
    assert_file_exists /etc/pihole/gravity_old.db

    run pihole-FTL sqlite3 "${BATS_TEST_TMPDIR}/old.db" "SELECT count(*) FROM gravity;"
    assert_output "0"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM domainlist;"
    assert_output "late.example.test"
    run pihole-FTL sqlite3 /etc/pihole/gravity_backups/gravity.db.1 "SELECT count(*) FROM domainlist;"
    assert_output "0"
}

@test "Gravity does not start while another gravity run holds the lock" {
    # Hold the lock on another file descriptor, like a concurrent gravity run would
    run bash -c "
        touch /etc/pihole/gravity.lock
        chown pihole:pihole /etc/pihole/gravity.lock
        (
            flock -n 9 || exit 99
            pihole -g
        ) 9>>/etc/pihole/gravity.lock
    "
    assert_failure 1
    assert_line --partial "${CROSS} Another gravity run is in progress, not starting a second one"
    refute_line --partial "Neutrino emissions detected"
    assert_file_not_exists /etc/pihole/gravity.db

    # The lock is released once the other run is gone
    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${TICK} Done."
}

@test "Gravity restores the database from a backup if copying the old data fails" {
    # Create a list and a client with a custom group, keep them in backup no. 1, then break the current database
    run bash -c "
        rm -rf /etc/pihole/gravity_backups
        echo 'restored.example.com' > /tmp/restore.txt
        chmod 644 /tmp/restore.txt
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///tmp/restore.txt'
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO [group] (name) VALUES ('restore test'); INSERT INTO client (ip) VALUES ('10.1.2.3'); INSERT INTO client_by_group (client_id, group_id) SELECT c.id, g.id FROM client c, [group] g WHERE c.ip = '10.1.2.3' AND g.name = 'restore test';\"
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'DROP TABLE client_by_group;'
        pihole -g
    "
    rm -f /tmp/restore.txt
    assert_success
    assert_line --partial "${CROSS} Unable to copy data from /etc/pihole/gravity.db to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 1"
    assert_line --partial "${TICK} Successfully restored from backup (/etc/pihole/gravity_backups/gravity.db.1 at"
    assert_line --partial "${INFO} Target: file:///tmp/restore.txt"
    assert_line --partial "${INFO} Number of gravity domains: 1 (1 unique domains)"
    assert_line --partial "${TICK} Done."

    # FTL uses the old database until the swap, so it has to keep its domains
    run pihole-FTL sqlite3 /etc/pihole/gravity_old.db "SELECT domain FROM gravity;"
    assert_output "restored.example.com"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT g.name FROM client_by_group cg JOIN client c ON c.id = cg.client_id JOIN [group] g ON g.id = cg.group_id WHERE c.ip = '10.1.2.3' AND g.id > 0;"
    assert_output "restore test"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT value FROM info WHERE property = 'gravity_restored';"
    refute_output "failed"
    assert_output --regexp "^[0-9]{4}-[0-9]{2}-[0-9]{2} "
}

@test "Gravity tries the next backup if restoring a backup fails" {
    # Keep the client in backups no. 1 and no. 2, then break the current database and backup no. 1
    run bash -c "
        rm -rf /etc/pihole/gravity_backups
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO [group] (name) VALUES ('restore test'); INSERT INTO client (ip) VALUES ('10.1.2.3'); INSERT INTO client_by_group (client_id, group_id) SELECT c.id, g.id FROM client c, [group] g WHERE c.ip = '10.1.2.3' AND g.name = 'restore test';\"
        pihole -g >/dev/null
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'DROP TABLE client_by_group;'
        pihole-FTL sqlite3 /etc/pihole/gravity_backups/gravity.db.1 'DROP TABLE client_by_group;'
        pihole -g
    "
    assert_success
    assert_line --partial "${CROSS} Unable to copy data from /etc/pihole/gravity.db to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 1"
    assert_line --partial "${CROSS} Unable to copy data from backup no. 1 to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 2"
    assert_line --partial "${TICK} Successfully restored from backup (/etc/pihole/gravity_backups/gravity.db.2 at"
    assert_line --partial "${TICK} Done."

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT g.name FROM client_by_group cg JOIN client c ON c.id = cg.client_id JOIN [group] g ON g.id = cg.group_id WHERE c.ip = '10.1.2.3' AND g.id > 0;"
    assert_output "restore test"
}

@test "Gravity reports a failed upstream lookup for a blocked list domain" {
    # A fake dig reports the list's domain as blocked (0.0.0.0) and fails the
    # lookup through the upstream server the way the real dig does: error text
    # on stdout and exit code 9
    run bash -c "
        mkdir -p /tmp/fakedig
        printf '%s\n' '#!/bin/bash' \
            'if [[ \"\$1\" == @* ]]; then echo \";; no servers could be reached\"; exit 9; fi' \
            'echo 0.0.0.0' > /tmp/fakedig/dig
        chmod 755 /tmp/fakedig /tmp/fakedig/dig
        source /opt/pihole/utils.sh
        setFTLConfigValue 'dns.upstreams' '[\"192.0.2.1\"]' > /dev/null
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://blocked.example.com/list.txt'
        PATH=\"/tmp/fakedig:\${PATH}\" pihole -g
    "
    rm -rf /tmp/fakedig
    assert_success
    assert_line --partial "${CROSS} Status: blocked.example.com is blocked by one of your lists. Using DNS server 192.0.2.1 instead"
    assert_line --partial "${CROSS} Status: Unable to resolve blocked.example.com using DNS server 192.0.2.1"
    refute_line --partial "Retrieval failed"
    refute_line --partial "curl:"
    assert_line --partial "${CROSS} List download failed: no cached list available"
    assert_line --partial "${TICK} Done."
}

@test "Gravity does not take an RRSIG record for a blocked list domain" {
    # A fake dig answers with an address and an unrequested RRSIG, like a resolver
    # that always returns DNSSEC records. The expiration timestamp contains
    # 0106040, which matches 0.0.0.0 if the dots are not taken literally
    run bash -c "
        mkdir -p /tmp/fakedig
        printf '%s\n' '#!/bin/bash' \
            'echo 192.0.2.10' \
            'echo \"A 8 2 3600 20270106040433 20261207040433 23854 example.com. c2lnbmF0dXJl\"' > /tmp/fakedig/dig
        chmod 755 /tmp/fakedig /tmp/fakedig/dig
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://signed.example.com/list.txt'
        PATH=\"/tmp/fakedig:\${PATH}\" pihole -g
    "
    rm -rf /tmp/fakedig
    assert_success
    assert_line --partial "${INFO} Target: https://signed.example.com/list.txt"
    refute_line --partial "is blocked by one of your lists"
    # The download itself is attempted, it fails because the host does not exist
    assert_line --partial "Retrieval failed"
    assert_line --partial "${TICK} Done."
}

# Run gravity for a list whose domain is blocked, with a fake dig which knows the
# domain on upstream servers only. It prints its arguments for those.
# $1: dns.upstreams, $2: dns.blocking.mode, $3: answer of dig to a blocked query
# shellcheck disable=SC2016 # Expand the variables inside the child shell.
run_gravity_blocked_domain() {
    run env UPSTREAMS="$1" MODE="$2" ANSWER="$3" bash -c '
        mkdir -p /tmp/fakedig
        printf "%s\n" "#!/bin/bash" \
            "if [[ \"\$1\" == @* ]]; then echo \"dig: \$*\" >&2; echo 127.0.0.1; else echo \"$ANSWER\"; fi" > /tmp/fakedig/dig
        chmod 755 /tmp/fakedig /tmp/fakedig/dig
        source /opt/pihole/utils.sh
        setFTLConfigValue dns.upstreams "$UPSTREAMS" > /dev/null
        setFTLConfigValue dns.blocking.mode "$MODE" > /dev/null
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "http://blocked.example.com/list.txt"
        PATH="/tmp/fakedig:${PATH}" pihole -g
        setFTLConfigValue dns.upstreams "[]" > /dev/null
        setFTLConfigValue dns.blocking.mode NULL > /dev/null
        rm -rf /tmp/fakedig
    '
    assert_success
    refute_line --partial "Unable to resolve"
}

@test "Gravity uses the first plain upstream server for a blocked list domain" {
    run_gravity_blocked_domain '["tls://dns.example@192.0.2.1", "192.0.2.2#5353", "192.0.2.3"]' NULL 0.0.0.0
    assert_line --partial "blocked.example.com is blocked by one of your lists. Using DNS server 192.0.2.2#5353 instead"
    assert_line "dig: @192.0.2.2 -p 5353 +short blocked.example.com"
}

@test "Gravity asks an encrypted upstream server over TLS for a blocked list domain" {
    run_gravity_blocked_domain '["tls://dns.example@192.0.2.1"]' NULL 0.0.0.0
    assert_line --partial "Using DNS server tls://dns.example@192.0.2.1 instead"
    assert_line "dig: @192.0.2.1 -p 853 +short +tls +tls-ca +tls-hostname=dns.example blocked.example.com"

    run_gravity_blocked_domain '["https://dns.example@[2001:db8::1]#8443/query"]' NULL 0.0.0.0
    assert_line "dig: @2001:db8::1 -p 8443 +short +https=/query +tls-ca +tls-hostname=dns.example blocked.example.com"

    run_gravity_blocked_domain '["h3://[2001:db8::1]"]' NULL 0.0.0.0
    assert_line "dig: @2001:db8::1 -p 443 +short +https=/dns-query +tls-ca +tls-hostname=2001:db8::1 blocked.example.com"
}

@test "Gravity detects a blocked list domain in blocking mode NX" {
    run_gravity_blocked_domain '["192.0.2.1"]' NX "; EDE: 15 (Blocked): (gravity)"
    assert_line --partial "blocked.example.com is blocked by one of your lists. Using DNS server 192.0.2.1 instead"

    # A name which does not exist in DNS may still be known to this host
    run_gravity_blocked_domain '["192.0.2.1"]' NX ";; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1"
    refute_line --partial "is blocked by one of your lists"
}

@test "Gravity takes over list changes for a custom database path with single quotes" {
    # The quotes have to stay part of one SQL string literal when the resync attaches the live database
    local gravityDir="/tmp/pi'hole's'gravity"
    # The second run waits for the connect timeout of its download, the lists are changed meanwhile
    run env GRAVITY_DIR="${gravityDir}" bash -c "
        rm -rf \"\${GRAVITY_DIR}\"
        mkdir -p \"\${GRAVITY_DIR}/listsCache\"
        chown -R pihole:pihole \"\${GRAVITY_DIR}\"
        pihole-FTL --config files.gravity \"\${GRAVITY_DIR}/gravity.db\" >/dev/null
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g >/dev/null
        pihole -g >/tmp/gravity.out 2>&1 &
        for i in \$(seq 1 100); do grep -q 'Target: http://10.0.0.1/list' /tmp/gravity.out && break; sleep 0.1; done
        pihole-FTL sqlite3 \"\${GRAVITY_DIR}/gravity.db\" \"INSERT INTO domainlist (type, domain) VALUES (1, 'added.during.gravity');\"
        wait
        pihole-FTL --config files.gravity /etc/pihole/gravity.db >/dev/null
        cat /tmp/gravity.out
        rm -f /tmp/gravity.out
    "
    assert_success
    assert_line --partial "${INFO} Storing gravity database in"
    assert_line --partial "${INFO} Target: http://10.0.0.1/list"
    assert_line --partial "${TICK} Done."
    refute_line --partial "Unable to take over list changes"

    run pihole-FTL sqlite3 "${gravityDir}/gravity.db" "SELECT domain FROM domainlist JOIN domainlist_by_group ON domainlist_id = id;"
    assert_output "added.during.gravity"

    # Both indexes must end up in the file at the quoted path
    run pihole-FTL sqlite3 "${gravityDir}/gravity.db" "SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name IN ('gravity', 'antigravity') ORDER BY name;"
    assert_success
    assert_line --index 0 "idx_antigravity"
    assert_line --index 1 "idx_gravity"

    rm -rf "${gravityDir}"
}

@test "Gravity keeps the lists, clients and groups of this run if taking over list changes fails" {
    # An extra column in the live client table makes the resync fail after it has already
    # replaced groups, domains and lists. The whole resync has to be rolled back.
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO [group] (name) VALUES ('resync test'); INSERT INTO client (ip) VALUES ('10.1.2.3'); INSERT INTO client_by_group (client_id, group_id) SELECT c.id, g.id FROM client c, [group] g WHERE c.ip = '10.1.2.3' AND g.name = 'resync test';\"
        pihole -g >/tmp/gravity.out 2>&1 &
        for i in \$(seq 1 100); do grep -q 'Target: http://10.0.0.1/list' /tmp/gravity.out && break; sleep 0.1; done
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'ALTER TABLE client ADD COLUMN extra TEXT;'
        wait
        cat /tmp/gravity.out
        rm -f /tmp/gravity.out
    "
    assert_success
    assert_line --partial "${INFO} Target: http://10.0.0.1/list"
    assert_line --partial "${CROSS} Unable to take over list changes made while gravity was running"
    assert_line --partial "${TICK} Done."

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT address FROM adlist JOIN adlist_by_group ON adlist_id = id;"
    assert_output "http://10.0.0.1/list"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT c.ip, g.name FROM client c JOIN client_by_group cg ON cg.client_id = c.id JOIN [group] g ON g.id = cg.group_id WHERE g.id > 0;"
    assert_output "10.1.2.3|resync test"
}

@test "Moving the lists cache uses a custom gravity path literally, not as a sed script" {
    # files.gravity can be set by a web admin. The cache directory derived from
    # it must not be able to end the substitution and run a sed command such as
    # GNU sed's "e" (GHSA-vr2p-4hp8-g79m)
    local base="${BATS_TEST_TMPDIR}"
    local newDir="${base}/x|g;e touch ${base}/pwned;s|y/listsCache"
    mkdir -p "${base}/etc/listsCache"
    printf 'abc  %s\n' "${base}/etc/listsCache/list.1.example.com.domains" > "${base}/etc/listsCache/list.1.example.com.domains.sha1"

    sed -n -e '/^replace_in_sha1_files() {$/,/^}$/p' -e '/^migrate_to_listsCache_dir() {$/,/^}$/p' /opt/pihole/gravity.sh > "${BATS_TEST_TMPDIR}/migrate.sh"
    run bash -c "
        source /opt/pihole/COL_TABLE
        source '${BATS_TEST_TMPDIR}/migrate.sh'
        piholeDir='${base}/etc'
        listsCacheDir='${newDir}'
        migrate_to_listsCache_dir
    "
    assert_success

    assert_not_exists "${base}/pwned"
    run cat "${newDir}/list.1.example.com.domains.sha1"
    assert_output "abc  ${newDir}/list.1.example.com.domains"
}

# Run gravity with one remote list (ID 1). The download is replaced by the given
# commands: LIST is the cached list, OUTPUT the file curl writes to, ETAG the one it
# saves the ETag to, and ARGS holds its arguments.
# shellcheck disable=SC2016 # Expand the variables inside the child shell.
gravity_with_download() {
    local download="${1}"
    shift
    env LIST="${CACHED_LIST}" DOWNLOAD="${download}" bash -c '
        dig() { echo 192.0.2.1; }
        curl() {
            [[ "$1" == "--connect-timeout" ]] || { command curl "$@"; return; }
            local OUTPUT="${*: -1}" ETAG="" ARGS=" $* " i
            for ((i = 1; i < $#; i++)); do
                [[ "${!i}" == "--etag-save" ]] && { i=$((i + 1)); ETAG="${!i}"; }
            done
            eval "${DOWNLOAD}"
        }
        export -f dig curl
        /opt/pihole/gravity.sh "$@"
    ' bash "$@"
}

# Create a database with this list and a cached copy of it
CACHED_LIST=/etc/pihole/listsCache/list.1.cache.example.com.domains
setup_cached_list() {
    /opt/pihole/gravity.sh --newdb
    /opt/pihole/gravity.sh --addadlist "${1:-https://cache.example.com/list}"
    rm -rf /etc/pihole/listsCache
    mkdir -p /etc/pihole/listsCache
    echo old.example.com > "${CACHED_LIST}"
    echo '"old"' > "${CACHED_LIST}.etag"
    chown -R pihole:pihole /etc/pihole/listsCache
}

@test "Gravity keeps the ETag of the cached list if a new download is not complete" {
    setup_cached_list

    # curl saves the ETag before the transfer is complete, and also for an empty reply
    local result
    for result in 'echo part > "${OUTPUT}"; echo "200;closed"; return 18' 'echo "200;"'; do
        run gravity_with_download 'echo "\"new\"" > "${ETAG}"; '"${result}"
        assert_success
        assert_line --partial "using previously cached list"
        run cat "${CACHED_LIST}" "${CACHED_LIST}.etag"
        assert_output "old.example.com
\"old\""
    done

    # A complete download replaces both
    run gravity_with_download 'echo "\"new\"" > "${ETAG}"; echo new.example.com > "${OUTPUT}"; echo "200;"'
    assert_success
    run cat "${CACHED_LIST}" "${CACHED_LIST}.etag"
    assert_output "new.example.com
\"new\""
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "new.example.com"
}

@test "Gravity does not compare dates if there is an ETag, or anything without a cached list" {
    setup_cached_list
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo "304;"'
    assert_line --regexp "args:.* --etag-compare ${CACHED_LIST}.etag "
    refute_line --regexp "args:.* -z "

    rm -f "${CACHED_LIST}.etag"
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo "304;"'
    assert_line --regexp "args:.* -z ${CACHED_LIST} "
    refute_line --regexp "args:.* --etag-compare "

    : > "${CACHED_LIST}"
    echo '"old"' > "${CACHED_LIST}.etag"
    chown pihole:pihole "${CACHED_LIST}.etag"
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo new.example.com > "${OUTPUT}"; echo "200;"'
    assert_line --partial "args:"
    refute_line --regexp "args:.* (-z|--etag-compare) "
    assert_line --partial "Number of gravity domains: 1 "
}

@test "Gravity keeps the cached list if the new one cannot be saved" {
    setup_cached_list
    # Like on a full disk: a part is written before mv fails
    mv() {
        if [[ "$2" == *.domains.new ]]; then echo part > "$2"; return 1; fi
        command mv "$@"
    }
    export -f mv
    run gravity_with_download 'echo "\"new\"" > "${ETAG}"; echo new.example.com > "${OUTPUT}"; echo "200;"'
    unset -f mv
    assert_success
    assert_line --partial "${CROSS} Unable to save the list to ${CACHED_LIST}"
    assert_line --partial "using previously cached list"

    run cat "${CACHED_LIST}" "${CACHED_LIST}.etag"
    assert_output "old.example.com
\"old\""
    assert_file_not_exists "${CACHED_LIST}.new"
}

@test "Gravity uses the cached list if a local list cannot be copied completely" {
    echo new.example.com > /tmp/local-list.txt
    chmod 644 /tmp/local-list.txt
    setup_cached_list "file:///tmp/local-list.txt"
    mv "${CACHED_LIST}" /etc/pihole/listsCache/list.1.local.domains
    cat() {
        if [[ "$2" == /tmp/local-list.txt ]]; then echo part.example.com; return 1; fi
        command cat "$@"
    }
    export -f cat
    run /opt/pihole/gravity.sh
    unset -f cat
    rm -f /tmp/local-list.txt
    assert_success
    assert_line --partial "Retrieval failed / empty list"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "old.example.com"
}

@test "Gravity keeps using the cached list if a forced download fails" {
    setup_cached_list
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo "404;Not found"; return 22' --force
    assert_success
    refute_line --regexp "args:.* (-z|--etag-compare) "
    assert_line --partial "using previously cached list"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "old.example.com"
}

@test "Gravity keeps the current database if the domains of a list cannot be added" {
    setup_cached_list
    command pihole-FTL sqlite3 /etc/pihole/gravity.db "INSERT INTO gravity VALUES ('keep.example.com', 1);"
    pihole-FTL() {
        if [[ "$2" == parseList ]]; then return 137; fi
        command pihole-FTL "$@"
    }
    export -f pihole-FTL
    run gravity_with_download 'echo "304;"'
    unset -f pihole-FTL
    assert_failure
    assert_line --partial "${CROSS} Unable to parse list ${CACHED_LIST}"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "keep.example.com"
}

@test "Gravity keeps the current database if the lists cache is not writable" {
    setup_cached_list
    pihole-FTL sqlite3 /etc/pihole/gravity.db "INSERT INTO gravity VALUES ('keep.example.com', 1);"
    chown root:root /etc/pihole/listsCache
    run gravity_with_download 'echo "304;"'
    chown pihole:pihole /etc/pihole/listsCache
    assert_failure
    assert_line --partial "${CROSS} Unable to write to /etc/pihole/listsCache, it must be writable for the user pihole"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "keep.example.com"
}

@test "Gravity uses a cached list that is not writable, and replaces it" {
    setup_cached_list
    echo "0  ${CACHED_LIST}" > "${CACHED_LIST}.sha1"
    chown root:root "${CACHED_LIST}" "${CACHED_LIST}.etag" "${CACHED_LIST}.sha1"
    chmod 644 "${CACHED_LIST}" "${CACHED_LIST}.etag" "${CACHED_LIST}.sha1"
    for result in 'echo "304;"' 'echo "404;Not found"; return 22'; do
        run gravity_with_download "${result}"
        assert_success
        run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
        assert_output "old.example.com"
    done

    run gravity_with_download 'echo new.example.com > "${OUTPUT}"; echo "200;"'
    assert_success
    refute_output --partial "Permission denied"
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "new.example.com"
    run stat -c %U "${CACHED_LIST}" "${CACHED_LIST}.sha1"
    assert_output "pihole
pihole"

    # An ETag that cannot be read is not sent
    echo '"old"' > "${CACHED_LIST}.etag"
    chown root:root "${CACHED_LIST}.etag"
    chmod 600 "${CACHED_LIST}.etag"
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo "404;Not found"; return 22'
    assert_success
    assert_line --partial "args:"
    refute_line --regexp "args:.* (-z|--etag-compare) "
}

@test "Gravity downloads a list again if the cached one is not readable" {
    setup_cached_list
    chown root:root "${CACHED_LIST}"
    chmod 600 "${CACHED_LIST}"
    run gravity_with_download 'echo "args:${ARGS}" >&2; echo new.example.com > "${OUTPUT}"; echo "200;"'
    assert_success
    assert_line --partial "${INFO} Unable to read ${CACHED_LIST}, downloading the list again"
    assert_line --partial "args:"
    refute_line --regexp "args:.* (-z|--etag-compare) "
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity;"
    assert_output "new.example.com"

    # Only this list is missing if the download fails
    chown root:root "${CACHED_LIST}"
    chmod 600 "${CACHED_LIST}"
    run gravity_with_download 'echo "404;Not found"; return 22'
    assert_success
    assert_line --partial "no cached list available"

    # The same if the file cannot be removed
    echo old.example.com > "${CACHED_LIST}"
    chmod 600 "${CACHED_LIST}"
    chown root:pihole /etc/pihole/listsCache
    chmod 1775 /etc/pihole/listsCache
    run gravity_with_download 'echo "304;"'
    chown pihole:pihole /etc/pihole/listsCache
    chmod 755 /etc/pihole/listsCache
    assert_success
    assert_line --partial "no cached list available"
}

@test "Gravity uses the port of the list address for a blocked list domain" {
    local url login="user:123"
    for url in "http://cache.example.com:8080/list 8080" "https://${login}@cache.example.com/list:1 443" "http://cache.example.com?a=:2 80"; do
        rm -f /etc/pihole/gravity.db
        setup_cached_list "${url% *}"
        dig() { if [[ "$1" == @* ]]; then echo 192.0.2.7; else echo 0.0.0.0; fi; }
        export -f dig
        run env DOWNLOAD='' bash -c '
            curl() {
                [[ "$1" == "--connect-timeout" ]] || { command curl "$@"; return; }
                echo "args: $* " >&2
                return 7
            }
            export -f curl
            /opt/pihole/gravity.sh
        '
        unset -f dig
        assert_line --partial " --resolve cache.example.com:${url#* }:192.0.2.7 "
    done
}

@test "Gravity only reads the database FTL is using while copying the lists" {
    # A group assignment without a list, client or domain is not copied, and not deleted either
    run bash -c "
        /opt/pihole/gravity.sh --newdb >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'PRAGMA foreign_keys=OFF; INSERT INTO domainlist_by_group VALUES (98, 0); INSERT INTO adlist_by_group VALUES (98, 0); INSERT INTO client_by_group VALUES (98, 0);'
        before=\$(sha256sum < /etc/pihole/gravity.db)
        /opt/pihole/gravity.sh >/dev/null
        [[ \"\$(sha256sum < /etc/pihole/gravity_old.db)\" == \"\${before}\" ]] && echo unchanged
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'SELECT (SELECT COUNT(*) FROM domainlist_by_group) + (SELECT COUNT(*) FROM adlist_by_group) + (SELECT COUNT(*) FROM client_by_group);'
    "
    assert_success
    assert_output "unchanged
0"
}

@test "Adding lists keeps the ones that are already in the database" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO adlist (address, comment) VALUES ('https://mine.example.com/list', 'mine');\"
        /opt/pihole/gravity.sh --addadlist 'https://mine.example.com/list' \"https://new.example.com/it's\"
    "
    assert_success
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT address, enabled, comment, group_id FROM adlist JOIN adlist_by_group ON adlist_id = id ORDER BY id;"
    assert_output "https://mine.example.com/list|1|mine|0
https://new.example.com/it's|1|Added during install|0"
}

@test "Gravity does not report a migration of the lists cache if there is nothing to migrate" {
    rm -rf /etc/pihole/listsCache /etc/pihole/list.*
    run /opt/pihole/gravity.sh
    assert_success
    assert_dir_exists /etc/pihole/listsCache
    refute_output --partial "lists cache directory"
    refute_output --partial "list's cache directory"
    refute_output --partial "${CROSS}"
}
