#!/usr/bin/env bash

# Pi-hole: A black hole for Internet advertisements
# (c) 2017 Pi-hole, LLC (https://pi-hole.net)
# Network-wide ad blocking via your own hardware.
#
# allowlist and denylist domains
#
# This file is copyright under the latest version of the EUPL.
# Please see LICENSE file for your rights under this license.

PI_HOLE_SCRIPT_DIR="/opt/pihole"
apifile="${PI_HOLE_SCRIPT_DIR}/api.sh"
# shellcheck source="./advanced/Scripts/api.sh"
source "${apifile}"

addmode=true
verbose=true
wildcard=false

domList=()

typeId=""
comment=""

colfile="/opt/pihole/COL_TABLE"
# shellcheck source="./advanced/Scripts/COL_TABLE"
source ${colfile}

helpFunc() {
    echo "Usage: pihole ${abbrv} [options] <domain> <domain2 ...>
Example: 'pihole ${abbrv} site.com', or 'pihole ${abbrv} site1.com site2.com'
${typeId^} one or more ${kindId} domains

Options:
  remove, delete, -d  Remove domain(s)
  -q, --quiet         Make output less verbose
  -h, --help          Show this help dialog
  -l, --list          Display domains
  --comment \"text\"    Add a comment to the domain. If adding multiple domains the same comment will be used for all"

  exit 0
}

CreateDomainList() {
    # Format domain into regex filter if requested
    local dom=${1} punycode
    if [[ "${wildcard}" == true ]]; then
        # The regex matches all subdomains without a leading "*."
        dom="${dom#\*.}"
        # Queries contain the punycode form of internationalized domains
        if [[ "${dom}" == *[^[:ascii:]]* ]]; then
            punycode="$(LC_ALL=C.UTF-8 pihole-FTL idn2 "${dom}" 2>/dev/null)" && dom="${punycode}"
        fi
        dom="(\\.|^)${dom//\./\\.}$"
    fi
    domList=("${domList[@]}" "${dom}")
}

AddDomain() {
    local json num data

    # Authenticate with the API
    LoginAPI

    # Prepare request to POST /api/domains/{type}/{kind}
    # Build JSON object of the following form
    #  {
    #    "domain": [ <domains> ],
    #    "comment": <comment>
    #  }
    # where <domains> is an array of domain strings and <comment> is a string
    # We use jq to build the JSON object
    json=$(jq --null-input --compact-output --arg domains "${domList[*]}" --arg comment "${comment}" '{domain: $domains | split(" "), comment: $comment}')

    # Send the request
    data=$(PostFTLData "domains/${typeId}/${kindId}" "${json}")

    LogoutAPI

    # If all items failed, FTL returns a single error instead of per-item results.
    if ! num=$(jq --exit-status '.processed.success | length' <<< "${data}") || [[ "${num}" -eq 0 ]]; then
        local error
        # Adding a domain again is not a failure
        if jq --exit-status '(.error.hint // .processed.errors[0].error) == "The item is already present"' <<< "${data}" > /dev/null; then
            [[ "${verbose}" == false ]] || echo -e "  ${TICK} Domain(s) already on the ${kindId} ${typeId}list"
            return 0
        fi
        # The reason can be in the message, with only the rejected domain as hint
        error=$(jq --raw-output '[.error.message, .error.hint // .processed.errors[0].error] | map(select(.)) | join(": ")' <<< "${data}")
        printf '  %s Failed to add domain(s): %s\n' "${CROSS}" "${error:-No response from FTL}" >&2
        return 1
    fi

    if [[ "${verbose}" == true ]]; then
        # Format the batch in one pass, including errors for individual items.
        jq --raw-output --arg tick "${TICK}" --arg cross "${CROSS}" \
            --arg blue "${COL_BLUE}" --arg nc "${COL_NC}" '
            def item: "    - \($blue)\(.item)\($nc)";
            def message:
                if .error == "UNIQUE constraint failed: domainlist.domain, domainlist.type"
                then "Domain already in the specified list" else .error end;
            .processed |
            "  \($tick) Added \(.success | length) domain(s):",
            (.success[] | item),
            (.errors | select(length > 0) |
                "  \($cross) Failed to add \(length) domain(s):",
                (.[] | item, "      \(message)"))' <<< "${data}"
    fi
}

RemoveDomain() {
    local json num data status

    # Authenticate with the API
    LoginAPI

    # Prepare request to POST /api/domains:batchDelete
    # Build JSON object of the following form
    #  [{
    #    "item": <domain>,
    #    "type": "${typeId}",
    #    "kind": "${kindId}",
    #  }]
    # where <domain> is the domain string and ${typeId} and ${kindId} are the type and kind IDs
    # We use jq to build the JSON object)
    json=$(jq --null-input --compact-output --arg domains "${domList[*]}" --arg typeId "${typeId}" --arg kindId "${kindId}" '[ $domains | split(" ")[] as $item | {item: $item, type: $typeId, kind: $kindId} ]')

    # Send the request
    data=$(PostFTLData "domains:batchDelete" "${json}" "status")
    # Separate the status from the data
    status=$(printf %s "${data#"${data%???}"}")
    data=$(printf %s "${data%???}")

    # If there is an .error object in the returned data, display it
    local error
    error=$(jq --compact-output <<< "${data}" '.error')
    if [[ ${error} != "null" && ${error} != "" ]]; then
        echo -e "  ${CROSS} Failed to remove domain(s):"
        echo -e "      $(jq <<< "${data}" '.error')"
        LogoutAPI
        return 1
    elif [[ "${verbose}" == true && "${status}" == "204" ]]; then
        echo -e "  ${TICK} Domain(s) removed from the ${kindId} ${typeId}list"
    elif [[ "${verbose}" == true && "${status}" == "404" ]]; then
        echo -e "  ${TICK} Requested domain(s) not found on ${kindId} ${typeId}list"
    elif [[ "${status}" != "204" && "${status}" != "404" ]]; then
        echo -e "  ${CROSS} Failed to remove domain(s): No response from FTL" >&2
        LogoutAPI
        return 1
    fi

    # Log out
    LogoutAPI
}

Displaylist() {
    local data

    # if either typeId or kindId is empty, we cannot display the list
    if [[ -z "${typeId}" ]] || [[ -z "${kindId}" ]]; then
        echo "  ${CROSS} Unable to display list. Please specify a list type and kind."
        exit 1
    fi

    # Authenticate with the API
    LoginAPI

    # Send the request
    data=$(GetFTLData "domains/${typeId}/${kindId}")

    # Display the list
    num=$(echo "${data}" | jq '.domains | length')
    if [[ "${num}" -gt 0 ]]; then
        echo -e "  ${TICK} Found ${num} domain(s) in the ${kindId} ${typeId}list:"
        # Parse the JSON only once. Every field is JSON-encoded (tojson), so
        # it cannot contain a raw tab or newline and is safe to split on tabs.
        local domain comment groups added modified
        local previous_added="" previous_modified="" added_date modified_date
        while IFS=$'\t' read -r domain comment groups added modified; do
            echo -e "    - ${COL_BLUE}${domain}${COL_NC}"
            echo -e "      Comment: ${comment}"
            echo -e "      Groups: ${groups}"
            if [[ -z "${previous_added}" || "${added}" != "${previous_added}" ]]; then
                previous_added=""
                if added_date=$(date -d @"${added}"); then
                    previous_added="${added}"
                fi
            fi
            echo -e "      Added: ${added_date}"
            if [[ -z "${previous_modified}" || "${modified}" != "${previous_modified}" ]]; then
                previous_modified=""
                if modified_date=$(date -d @"${modified}"); then
                    previous_modified="${modified}"
                fi
            fi
            echo -e "      Last modified: ${modified_date}"
        done < <(jq --raw-output '.domains[] | [(.domain | tojson), (.comment | tojson), (.groups | tojson), (.date_added | tojson), (.date_modified | tojson)] | join("\t")' <<< "${data}")
    else
        echo -e "  ${INFO} No domains found in the ${kindId} ${typeId}list"
    fi

    # Log out
    LogoutAPI

    # Return early without adding/deleting domains
    exit 0
}

GetComment() {
    comment="$1"
    if [[ "${comment}" =~ [^a-zA-Z0-9_\#:/\.,\ -] ]]; then
        echo "  ${CROSS} Found invalid characters in domain comment!"
        exit 1
    fi
}

while (( "$#" )); do
    case "${1}" in
        "allow" | "allowlist" ) kindId="exact"; typeId="allow"; abbrv="allow";;
        "deny" | "denylist"   ) kindId="exact"; typeId="deny"; abbrv="deny";;
        "--allow-regex" | "allow-regex" ) kindId="regex"; typeId="allow"; abbrv="--allow-regex";;
        "--allow-wild" | "allow-wild" ) kindId="regex"; typeId="allow"; wildcard=true; abbrv="--allow-wild";;
        "--regex" | "regex"   ) kindId="regex"; typeId="deny"; abbrv="--regex";;
        "--wild" | "wildcard" ) kindId="regex"; typeId="deny"; wildcard=true; abbrv="--wild";;
        "-d" | "remove" | "delete" ) addmode=false;;
        "-q" | "--quiet"     ) verbose=false;;
        "-h" | "--help"      ) helpFunc;;
        "-l" | "--list"      ) Displaylist;;
        "--comment"          ) GetComment "${2}"; shift;;
        *                    ) CreateDomainList "${1}";;
    esac
    shift
done

shift

if [[ ${#domList[@]} == 0 ]]; then
    helpFunc
fi

if ${addmode}; then
    AddDomain
else
    RemoveDomain
fi
