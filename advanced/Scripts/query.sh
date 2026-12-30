#!/usr/bin/env sh

# Pi-hole: A black hole for Internet advertisements
# (c) 2023 Pi-hole, LLC (https://pi-hole.net)
# Network-wide ad blocking via your own hardware.
#
# Search Adlists
#
# This file is copyright under the latest version of the EUPL.
# Please see LICENSE file for your rights under this license.

# Globals
PI_HOLE_INSTALL_DIR="/opt/pihole"
max_results="20"
partial="false"
domain=""

# Source color table
colfile="/opt/pihole/COL_TABLE"
# shellcheck source="./advanced/Scripts/COL_TABLE"
. "${colfile}"

# Source api functions
# shellcheck source="./advanced/Scripts/api.sh"
. "${PI_HOLE_INSTALL_DIR}/api.sh"

Help() {
    echo "Usage: pihole -q [option] <domain>
Example: 'pihole -q --partial domain.com'
Query the adlists for a specified domain

Options:
  --partial            Search the adlists for partially matching domains
  --all                Show up to 10000 matches per result category
  -h, --help           Show this help dialog"
    exit 0
}

GenerateOutput() {
    local search_type_str=exactly
    if [ "${partial}" = true ]; then
        search_type_str=partially
    fi

    local description="${search_type_str} matching '${COL_BLUE}${domain}${COL_NC}'."
    # Group the returned rows once and keep regexes and URLs intact, including commas.
    printf %s "$1" | jq --raw-output --exit-status \
        --arg term "${domain}" --arg description "${description}" --argjson partial "${partial}" \
        --arg blue "${COL_BLUE}" --arg green "${COL_GREEN}" --arg red "${COL_RED}" --arg nc "${COL_NC}" '
        def disabled: if .enabled == false then " (disabled)" else "" end;
        .search |
        (.gravity | group_by(.address, .type)) as $lists |
        ((.domains | length) + (.gravity | length)) as $shown |
        "Found \(.domains | length) domains \($description)\n",
        (.domains[] | "  - \($green)\(.domain)\($nc) (type: \(.kind) \(.type) domain)\(disabled)\n"),
        "Found \($lists | length) lists \($description)\n",
        ($lists[] |
            (.[0] | if .type == "block" then $red else $green end) as $color |
            (.[0] | "  - \($blue)\(.address)\($nc) (\($color)\(.type)\($nc))\(disabled)\n"),
            (.[] | "    - \($green)\(.domain)\($nc)"), "\n"),
        if .results.total > $shown then
            "Showing \($shown) of \(.results.total) matches."
        elif $shown == 0 and $partial == false then
            "Hint: Try partial matching with", "  \($green)pihole -q --partial \($term)\($nc)\n"
        else empty end'
}

Main() {
    local data

    if [ -z "${domain}" ]; then
        echo "No domain specified"
        exit 1
    fi
    # domains are lowercased and converted to punycode by FTL since
    # https://github.com/pi-hole/FTL/pull/1715
    # no need to do it here

    # Authenticate with FTL
    LoginAPI

    data=$(GetFTLData "search/${domain}?N=${max_results}&partial=${partial}")

    LogoutAPI

    # GetFTLData returns only the HTTP status when the request fails.
    case "${data}" in
        ""|[0-9][0-9][0-9])
            printf 'Search failed (HTTP status %s)\n' "${data:-unknown}" >&2
            exit 1 ;;
    esac
    GenerateOutput "${data}"
}

# Process all options (if present)
while [ "$#" -gt 0 ]; do
    case "$1" in
    "-h" | "--help") Help ;;
    "--partial") partial="true" ;;
    "--all") max_results=10000 ;; # hard-coded FTL limit
    *) domain=$1 ;;
    esac
    shift
done

Main "${domain}"
