#!/usr/bin/env bash

# Pi-hole: A black hole for Internet advertisements
# (c) 2017 Pi-hole, LLC (https://pi-hole.net)
# Network-wide ad blocking via your own hardware.
#
# Usage: "pihole -g"
# Compiles a list of ad-serving domains by downloading them from multiple sources
#
# This file is copyright under the latest version of the EUPL.
# Please see LICENSE file for your rights under this license.

export LC_ALL=C

# Never run gravity as root, as it writes to paths taken from the pihole-owned config.
# /etc/pihole may still be root-owned when gravity runs before the FTL prestart script.
# Without a terminal on stdin, mv replaces leftover root-owned files instead of prompting
if [[ "${EUID}" -eq 0 ]]; then
  chown pihole:pihole /etc/pihole
  exec setpriv --reuid=pihole --regid=pihole --init-groups -- bash "$0" "$@" </dev/null
fi

PI_HOLE_SCRIPT_DIR="/opt/pihole"
# Source utils.sh for GetFTLConfigValue
utilsfile="${PI_HOLE_SCRIPT_DIR}/utils.sh"
# shellcheck source=./advanced/Scripts/utils.sh
. "${utilsfile}"

coltable="${PI_HOLE_SCRIPT_DIR}/COL_TABLE"
# shellcheck source=./advanced/Scripts/COL_TABLE
. "${coltable}"
# shellcheck source=./advanced/Scripts/database_migration/gravity-db.sh
. "/etc/.pihole/advanced/Scripts/database_migration/gravity-db.sh"

basename="pihole"
PIHOLE_COMMAND="/usr/local/bin/${basename}"

piholeDir="/etc/${basename}"

piholeGitDir="/etc/.pihole"
GRAVITYDB=$(getFTLConfigValue files.gravity)
GRAVITY_TMPDIR=$(getFTLConfigValue files.gravity_tmp)
gravityDBschema="${piholeGitDir}/advanced/Templates/gravity.db.sql"
gravityDBcopy="${piholeGitDir}/advanced/Templates/gravity_copy.sql"
gravityDBresync="${piholeGitDir}/advanced/Templates/gravity_resync.sql"

domainsExtension="domains"
curl_connect_timeout=10
# Give up on a server which sends nothing for this many seconds
curl_stall_timeout=120
etag_support=false

# Check gravity temp directory
if [ ! -d "${GRAVITY_TMPDIR}" ] || [ ! -w "${GRAVITY_TMPDIR}" ]; then
  echo -e "  ${COL_RED}Gravity temporary directory does not exist or is not a writeable directory, falling back to /tmp. ${COL_NC}"
  GRAVITY_TMPDIR="/tmp"
fi

# Set this only after sourcing pihole-FTL.conf as the gravity database path may
# have changed
gravityDBfile="${GRAVITYDB}"
gravityDBfile_default="${piholeDir}/gravity.db"
gravityTEMPfile="${GRAVITYDB}_temp"
gravityDIR="${gravityDBfile%/*}"
gravityOLDfile="${gravityDIR}/gravity_old.db"
gravityBCKdir="${gravityDIR}/gravity_backups"
gravityBCKfile="${gravityBCKdir}/gravity.db"

# Gravity aux files directory
listsCacheDir="${gravityDIR}/listsCache"

fix_owner_permissions() {
  # Fix ownership and permissions for the specified file
  # User and group are set to pihole:pihole
  # Permissions are set to 664 (rw-rw-r--)
  chown pihole:pihole "${1}"
  chmod 664 "${1}"

  # Ensure the containing directory is owned by pihole:pihole
  # so the pihole user can write to it without requiring group-write
  # permissions (which would change the directory mode unexpectedly)
  chown pihole:pihole "${1%/*}"
}

# Generate new SQLite3 file from schema template
generate_gravity_database() {
  if ! pihole-FTL sqlite3 -ni "${gravityDBfile}" <"${gravityDBschema}"; then
    echo -e "   ${CROSS} Unable to create ${gravityDBfile}"
    gravity_Cleanup "error"
  fi
  fix_owner_permissions "${gravityDBfile}"
}

# Build gravity tree
gravity_build_tree() {
  local table="$1"
  local str
  str="Building ${table} tree"
  echo -ne "  ${INFO} ${str}..."

  # SQLite sizes the sorter from the main database cache, so attach the file and
  # limit only its page cache. A failed build is discarded before the swap.
  local db_sql=${gravityTEMPfile//"'"/"''"}

  # The index is intentionally not UNIQUE as poor quality adlists may contain domains more than once
  output=$({ pihole-FTL sqlite3 -ni :memory: "
    ATTACH DATABASE '${db_sql}' AS build;
    PRAGMA build.cache_size=256;
    PRAGMA build.journal_mode=MEMORY;
    CREATE INDEX build.idx_${table} ON ${table} (domain, adlist_id);"; } 2>&1 >/dev/null)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to build ${table} tree in ${gravityTEMPfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"
    echo -e "  ${INFO} If you have a large amount of domains, make sure your Pi-hole has enough RAM available\\n"
    gravity_Cleanup "error"
  fi
  echo -e "${OVER}  ${TICK} ${str}"
}

# Rotate gravity backup files
rotate_gravity_backup() {
  for i in {9..1}; do
    if [ -f "${gravityBCKfile}.${i}" ]; then
      mv "${gravityBCKfile}.${i}" "${gravityBCKfile}.$((i + 1))"
    fi
  done
}

# Take over the list changes made while gravity was running, keeping what this run
# found out about each list
gravity_resync_lists() {
  local target="${1}" resyncGravity
  resyncGravity="$(<"${gravityDBresync}")" || return 1
  if [[ "${gravityDBfile}" != "${gravityDBfile_default}" ]]; then
    # Replace default gravity script location by custom location, doubling
    # single quotes so the path stays one SQL string literal
    local gravityDBfile_sql=${gravityDBfile//"'"/"''"}
    resyncGravity="${resyncGravity//"${gravityDBfile_default}"/"${gravityDBfile_sql}"}"
  fi

  # An empty database has no download results to keep, so the same resync
  # copies the old list statistics into the backup unchanged. Only the
  # unpublished backup uses an in-memory rollback journal.
  if [[ "${target}" != "${gravityTEMPfile}" ]]; then
    resyncGravity="PRAGMA journal_mode=MEMORY;
$(<"${gravityDBschema}")
DROP TABLE gravity;
DROP TABLE antigravity;
${resyncGravity}
BEGIN;
INSERT OR REPLACE INTO main.info SELECT * FROM OLD.info;
DELETE FROM main.sqlite_sequence;
INSERT INTO main.sqlite_sequence SELECT * FROM OLD.sqlite_sequence;
COMMIT;"
  fi

  pihole-FTL sqlite3 -ni -bail "${target}" <<<"${resyncGravity}"
}

# Build the small backup directly. FTL can still be reading the old database
# even after we have moved the new one into place.
gravity_backup_database() {
  local backup="${gravityBCKfile}.new"
  rm -f "${backup}"
  if ! output=$(gravity_resync_lists "${backup}" 2>&1 >/dev/null); then
    echo -e "\\n  ${CROSS} Unable to create gravity backup\\n"
    echo -e "  ${CROSS} ${output}\\n"
    rm -f "${backup}"
    return
  fi
  fix_owner_permissions "${backup}"

  # If multiple gravityBCKfile's are present (appended with a number), rotate them
  # We keep at most 10 backups
  rotate_gravity_backup
  mv "${backup}" "${gravityBCKfile}.1"
}

# Copy data from old to new database file and swap them
gravity_swap_databases() {
  str="Swapping databases"
  echo -ne "  ${INFO} ${str}..."

  # Swap databases and remove or conditionally rename old database
  # Number of available blocks on disk
  # Busybox Compat: `stat` long flags unsupported
  #   -f flag is short form of --file-system.
  #   -c flag is short form of --format.
  availableBlocks=$(stat -f -c "%a" "${gravityDIR}")
  # Number of blocks, used by gravity.db
  gravityBlocks=$(stat -c "%b" "${gravityDBfile}")
  # A hard link needs no space. Only fall back to a copy if available disk space
  # is at least twice the size of the existing gravity.db. Better be safe than sorry...
  oldAvail=false
  if [ -f "${gravityDBfile}" ]; then
    if ln -f "${gravityDBfile}" "${gravityOLDfile}" 2>/dev/null; then
      oldAvail=true
    elif [ "${availableBlocks}" -gt "$((gravityBlocks * 2))" ] && cp -p "${gravityDBfile}" "${gravityOLDfile}"; then
      oldAvail=true
    fi
  fi

  # Check if the backup directory exists
  if [ ! -d "${gravityBCKdir}" ]; then
    mkdir -p "${gravityBCKdir}" && chown pihole:pihole "${gravityBCKdir}"
  fi

  # After a restore, the lists come from a backup and not from the old database
  if [[ "${gravityRestored:-}" != true ]]; then
    gravity_backup_database

    # Pick up list changes made while preparing the backup.
    if ! output=$(gravity_resync_lists "${gravityTEMPfile}" 2>&1); then
      echo -e "\\n  ${CROSS} Unable to take over list changes made while gravity was running\\n"
      echo -e "  ${CROSS} ${output}\\n"
    fi
  fi
  mv "${gravityTEMPfile}" "${gravityDBfile}" || return 1
  echo -e "${OVER}  ${TICK} ${str}"

  if ${oldAvail}; then
    echo -e "  ${TICK} The old database remains available"
  fi
}

# Update timestamp when the gravity table was last updated successfully
update_gravity_timestamp() {
  output=$({ printf ".timeout 30000\\nINSERT OR REPLACE INTO info (property,value) values ('updated',cast(strftime('%%s', 'now') as int));" | pihole-FTL sqlite3 -ni "${gravityTEMPfile}"; } 2>&1)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to update gravity timestamp in database ${gravityTEMPfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"
    gravity_Cleanup "error"
  fi
  return 0
}

database_adlist_table_from_array() {

    # Check if the gravity database exists
    if [[ ! -f "${gravityDBfile}" ]]; then
        echo -e "  ${CROSS} Gravity database ${gravityDBfile} does not exist"
        gravity_Cleanup "error"
    fi

    # Add adlists to gravity database
    local tmpFile
    local -a blocklists=("$@")

    # Create a temporary file with random filename with '.gravity' suffix.
    # Note: '--suffix' requires GNU mktemp (coreutils), which is not pre-installed on Alpine, but it is installed as Pi-hole dependency.
    tmpFile="$(mktemp -p "${GRAVITY_TMPDIR}" --suffix=".gravity")"

    # Loop over all URLs in the blocklists array
    for url in "${blocklists[@]}"; do
        # Only add non-empty URLs
        if [[ -n "${url}" ]]; then
            # A list which is already in the table is left as it is
            printf "INSERT OR IGNORE INTO adlist (address, enabled, comment) VALUES ('%s', 1, 'Added during install');\\n" "${url//"'"/"''"}" >>"${tmpFile}"
        fi
    done

    # Store lists in database adlist table
    output=$({ pihole-FTL sqlite3 -ni -cmd ".timeout 30000" "${gravityDBfile}" <"${tmpFile}"; } 2>&1)
    status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to fill adlist table in database ${gravityDBfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"
    gravity_Cleanup "error"
  fi

    # Delete tmpFile
    rm -f "${tmpFile}" 2>/dev/null
}

# Check if a column with name ${2} exists in gravity table with name ${1}
gravity_column_exists() {
  output=$({ printf ".timeout 30000\\nSELECT EXISTS(SELECT * FROM pragma_table_info('%s') WHERE name='%s');\\n" "${1}" "${2}" | pihole-FTL sqlite3 -ni "${gravityTEMPfile}"; } 2>&1)
  if [[ "${output}" == "1" ]]; then
    return 0 # Bash 0 is success
  fi

  return 1 # Bash non-0 is failure
}

# Update number of domain on this list. We store this in the "old" database as all values in the new database will later be overwritten
database_adlist_number() {
  # Only try to set number of domains when this field exists in the gravity database
  if ! gravity_column_exists "adlist" "number"; then
    return
  fi

  output=$({ printf ".timeout 30000\\nUPDATE adlist SET number = %i, invalid_domains = %i WHERE id = %i;\\n" "${2}" "${3}" "${1}" | pihole-FTL sqlite3 -ni "${gravityTEMPfile}"; } 2>&1)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to update number of domains in adlist with ID ${1} in database ${gravityTEMPfile}\\n "
    echo -e "  ${CROSS} ${output}\\n"
    gravity_Cleanup "error"
  fi
}

# Update status of this list. We store this in the "old" database as all values in the new database will later be overwritten
database_adlist_status() {
  # Only try to set the status when this field exists in the gravity database
  if ! gravity_column_exists "adlist" "status"; then
    return
  fi

  output=$({ printf ".timeout 30000\\nUPDATE adlist SET status = %i WHERE id = %i;\\n" "${2}" "${1}" | pihole-FTL sqlite3 -ni "${gravityTEMPfile}"; } 2>&1)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to update status of adlist with ID ${1} in database ${gravityTEMPfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"
    gravity_Cleanup "error"
  fi
}

# Creates a fresh gravity database if not present and checks if an update is needed if it already exists
create_or_update_database() {
  # Create database file only if not present
  if [ ! -e "${gravityDBfile}" ]; then
    # Create new database file - note that this will be created in version 1
    echo -e "  ${INFO} Creating new gravity database"
    if ! generate_gravity_database; then
      echo -e "   ${CROSS} Error creating new gravity database. Please contact support."
      gravity_Cleanup "error"
    fi
  fi

  # Check if gravity database needs to be updated
  upgrade_gravityDB "${gravityDBfile}"
}

# Determine if DNS resolution is available before proceeding
gravity_CheckDNSResolutionAvailable() {
  local lookupDomain="raw.githubusercontent.com"

  # Determine if $lookupDomain is resolvable
  if timeout 4 getent hosts "${lookupDomain}" &>/dev/null; then
    echo -e "${OVER}  ${TICK} DNS resolution is available\\n"
    return 0
  else
    echo -e "  ${CROSS} DNS resolution is currently unavailable"
  fi

  str="Waiting up to 120 seconds for DNS resolution..."
  echo -ne "  ${INFO} ${str}"

 # Default DNS timeout is two seconds, plus 1 second for each dot > 120 seconds
  for ((i = 0; i < 40; i++)); do
      if getent hosts github.com &> /dev/null; then
        # If we reach this point, DNS resolution is available
        echo -e "${OVER}  ${TICK} DNS resolution is available"
        return 0
      fi
      # Append one dot for each second waiting
      echo -ne "."
      sleep 1
  done

  # DNS resolution is still unavailable after 120 seconds
    echo -e "   ${CROSS} No DNS resolution available. Please contact support."
    gravity_Cleanup "error"

}

# Function: try_restore_backup
# Description: Attempts to restore the previous Pi-hole gravity database from a
#              backup file. If a backup exists, it prepares a new gravity
#              database from it. The gravity database used by FTL stays in place
#              until the databases are swapped. If the restoration is
#              successful, it returns 0. Otherwise, it returns 1.
# Returns:
#   0 - If the backup is successfully restored.
#   1 - If no backup is available or if the restoration fails.
try_restore_backup () {
  local num filename timestamp restoreFile restoreFile_sql restoreSQL
  num=$1
  filename="${gravityBCKfile}.${num}"
  # Check if a backup exists
  if [ -f "${filename}" ]; then
    echo -e "  ${INFO} Attempting to restore previous database from backup no. ${num}"

    # Work on a copy, as the copying script modifies its source. If the backup
    # was successfully copied, prepare a new gravity database from it
    restoreFile="$(mktemp -p "${GRAVITY_TMPDIR}" --suffix=".gravity")"
    if cp "${filename}" "${restoreFile}"; then
      # The failed copy attempt may have left the temporary database empty,
      # partially filled or missing, so start again from the schema
      rm -f "${gravityTEMPfile}" >/dev/null 2>&1
      output=$({ pihole-FTL sqlite3 -ni "${gravityTEMPfile}" <"${gravityDBschema}"; } 2>&1)
      status="$?"
      if [[ "${status}" -ne 0 ]]; then
        echo -e "  ${CROSS} Unable to create new database ${gravityTEMPfile}"
        echo -e "  ${CROSS} ${output}\\n"
        return 1
      fi

      # Double single quotes so the path stays one SQL string literal
      restoreFile_sql=${restoreFile//"'"/"''"}
      restoreSQL="$(<"${gravityDBcopy}")"
      restoreSQL="${restoreSQL//"${gravityDBfile_default}"/"${restoreFile_sql}"}"
      output=$({ pihole-FTL sqlite3 -ni "${gravityTEMPfile}" <<<"${restoreSQL}"; } 2>&1)
      status="$?"
      rm -f "${restoreFile}"

      # Error checking: try the next backup instead of giving up
      if [[ "${status}" -ne 0 ]]; then
        echo -e "  ${CROSS} Unable to copy data from backup no. ${num} to ${gravityTEMPfile}"
        echo -e "  ${CROSS} ${output}\\n"
        return 1
      fi

      # Get the timestamp of the backup file in a human-readable format
      # Note that this timestamp will be in the server timezone, this may be
      # GMT, e.g., on a Raspberry Pi where the default timezone has never been
      # changed
      timestamp=$(date -r "${filename}" "+%Y-%m-%d %H:%M:%S %Z")

      # Add a record to the info table to indicate that the gravity database was restored
      pihole-FTL sqlite3 "${gravityTEMPfile}" "INSERT OR REPLACE INTO info (property,value) values ('gravity_restored','${timestamp}');"
      echo -e "  ${TICK} Successfully restored from backup (${gravityBCKfile}.${num} at ${timestamp})"
      return 0
    else
      echo -e "  ${CROSS} Unable to restore backup no. ${num}"
      return 1
    fi
  fi

  echo -e "  ${CROSS} Backup no. ${num} not available"
  return 1
}

# Retrieve blocklist URLs and parse domains from adlist.list
gravity_DownloadBlocklists() {
  echo -e "  ${INFO} ${COL_BOLD}Neutrino emissions detected${COL_NC}..."

  if [[ "${gravityDBfile}" != "${gravityDBfile_default}" ]]; then
    echo -e "  ${INFO} Storing gravity database in ${COL_BOLD}${gravityDBfile}${COL_NC}"
  fi

  local url domain str compression adlist_type directory success
  echo ""

  # Prepare new gravity database
  str="Preparing new gravity database"
  echo -ne "  ${INFO} ${str}..."
  rm -f "${gravityTEMPfile}" >/dev/null 2>&1
  output=$({ pihole-FTL sqlite3 -ni "${gravityTEMPfile}" <"${gravityDBschema}"; } 2>&1)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to create new database ${gravityTEMPfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"
    gravity_Cleanup "error"
  else
    echo -e "${OVER}  ${TICK} ${str}"
  fi

  str="Creating new gravity databases"
  echo -ne "  ${INFO} ${str}..."

  # Gravity copying SQL script
  copyGravity="$(cat "${gravityDBcopy}")"
  if [[ "${gravityDBfile}" != "${gravityDBfile_default}" ]]; then
    # Replace default gravity script location by custom location, doubling
    # single quotes so the path stays one SQL string literal
    local gravityDBfile_sql=${gravityDBfile//"'"/"''"}
    copyGravity="${copyGravity//"${gravityDBfile_default}"/"${gravityDBfile_sql}"}"
  fi

  output=$({ pihole-FTL sqlite3 -ni "${gravityTEMPfile}" <<<"${copyGravity}"; } 2>&1)
  status="$?"

  if [[ "${status}" -ne 0 ]]; then
    echo -e "\\n  ${CROSS} Unable to copy data from ${gravityDBfile} to ${gravityTEMPfile}\\n"
    echo -e "  ${CROSS} ${output}\\n"

    # Try to attempt a backup restore
    success=false
    if [[ -d "${gravityBCKdir}" ]]; then
      for i in {1..10}; do
        if try_restore_backup "${i}"; then
          success=true
          gravityRestored=true
          break
        fi
      done
    fi

    # If none of the attempts worked, exit
    if [[ "${success}" == false ]]; then
        pihole-FTL sqlite3 "${gravityTEMPfile}" "INSERT OR REPLACE INTO info (property,value) values ('gravity_restored','failed');"
        echo -e "   ${CROSS} Unable to create gravity database. Please try again later. If the problem persists, please contact support."
        gravity_Cleanup "error"
    fi

    echo -e "  ${TICK} ${str}"
  else
    echo -e "${OVER}  ${TICK} ${str}"
  fi

  # Read the enabled lists from the copy made above. A failed query must not be
  # mistaken for having no lists, this would empty the gravity database
  local lists id type
  if ! lists=$(pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "SELECT id, type, address FROM vw_adlist;"); then
    echo -e "  ${CROSS} Unable to read enabled lists"
    gravity_Cleanup "error"
  fi

  local -a sources=() sourceIDs=() sourceTypes=()
  while IFS='|' read -r id type url; do
    sourceIDs+=("${id}")
    sourceTypes+=("${type}")
    sources+=("${url}")
  done <<<"${lists}"

  # Parse source domains from $sources
  mapfile -t sourceDomains <<<"$(
    # Logic: Split by folder/port
    awk -F '[/:?#]' '{
      # Remove URL protocol
      gsub(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, "", $0)

      # Remove optional credentials "username:password@", but keep other "@" characters,
      # if present (see https://github.com/pi-hole/pi-hole/issues/6685)
      gsub(/^[^\/?#@]*@/, "", $0)

      if(length($1)>0){print $1}
      else {print "local"}
    }' <<<"$(printf '%s\n' "${sources[@]}")" 2>/dev/null
  )"

  local str="Pulling blocklist source list into range"
  echo -e "${OVER}  ${TICK} ${str}"

  if [[ -z "${sources[*]}" ]] || [[ -z "${sourceDomains[*]}" ]]; then
    echo -e "  ${INFO} No source list found, or it is empty"
    echo ""
    unset sources
  fi

  # Use compression to reduce the amount of data that is transferred
  # between the Pi-hole and the ad list provider. Use this feature
  # only if it is supported by the locally available version of curl
  if curl -V | grep -q "Features:.* libz"; then
    compression="--compressed"
    echo -e "  ${INFO} Using libz compression\n"
  else
    compression=""
    echo -e "  ${INFO} Libz compression not available\n"
  fi

  # Check if etag is supported by the locally available version of curl
  # (available as of curl 7.68.0, released Jan 2020)
  # https://github.com/curl/curl/pull/4543 +
  # https://github.com/curl/curl/pull/4678
  if curl --help all | grep -q "etag-save"; then
    etag_support=true
  fi

  # Loop through $sources and download each one
  for ((i = 0; i < "${#sources[@]}"; i++)); do
    url="${sources[${i}]}"
    domain="${sourceDomains[${i}]}"
    id="${sourceIDs[${i}]}"
    # Accept only plain numbers, the type is compared arithmetically and the ID ends up in file names
    if [[ ! "${id}" =~ ^[0-9]+$ || ! "${sourceTypes[${i}]}" =~ ^[0-9]+$ ]]; then
      echo -e "  ${CROSS} Invalid list ID or type, ignoring ${url}"
      echo ""
      continue
    fi
    if [[ "${sourceTypes[${i}]}" -eq "0" ]]; then
      # Gravity list
      str="blocklist"
      adlist_type="gravity"
    else
      # AntiGravity list
      str="allowlist"
      adlist_type="antigravity"
    fi

    # Save the file as list.#.domain
    saveLocation="${listsCacheDir}/list.${id}.${domain}.${domainsExtension}"
    activeDomains[i]="${saveLocation}"

    # Check if we can write to the save location file without actually creating
    # it (in case it doesn't exist)
    # First, check if the directory is writable
    directory="${saveLocation%/*}"
    if [ ! -w "${directory}" ]; then
      echo -e "  ${CROSS} Unable to write to ${directory}, it must be writable for the user pihole"
      gravity_Cleanup "error"
    fi
    # Then, remove files that cannot be used. The cached list only has to be
    # readable, as a new one replaces the file instead of writing to it
    if [ -e "${saveLocation}" ] && [ ! -r "${saveLocation}" ]; then
      echo -e "  ${INFO} Unable to read ${saveLocation}, downloading the list again"
      rm -f "${saveLocation}"
    fi
    if [ ! -w "${saveLocation}.sha1" ]; then
      rm -f "${saveLocation}.sha1"
    fi

    echo -e "  ${INFO} Target: ${url}"
    local regex check_url
    # Check for characters NOT allowed in URLs
    regex="[^a-zA-Z0-9:/?&%=~._()-;]"

    # this will remove first @ that is after schema and before domain
    # \1 is optional schema, \2 is userinfo
    check_url="$(sed -re 's#([^:/]*://)?([^/]+)@#\1\2#' <<<"${url}")"

    if [[ "${check_url}" =~ ${regex} ]]; then
      echo -e "  ${CROSS} Invalid Target"
    else
      timeit gravity_DownloadBlocklistFromUrl "${url}" "${sourceIDs[${i}]}" "${saveLocation}" "${compression}" "${adlist_type}" "${domain}"
    fi
    echo ""
  done

  DownloadBlocklists_done=true
}

compareLists() {
  local adlistID="${1}" target="${2}"

  # Verify checksum when an older checksum exists
  if [[ -s "${target}.sha1" ]]; then
    if ! sha1sum --check --status --strict "${target}.sha1"; then
      # The list changed upstream, we need to update the checksum
      sha1sum "${target}" >"${target}.sha1"
      fix_owner_permissions "${target}.sha1"
      echo "  ${INFO} List has been updated"
      database_adlist_status "${adlistID}" "1"
    else
      echo "  ${INFO} List stayed unchanged"
      database_adlist_status "${adlistID}" "2"
    fi
  else
    # No checksum available, create one for comparing on the next run
    sha1sum "${target}" >"${target}.sha1"
    fix_owner_permissions "${target}.sha1"
    # We assume here it was changed upstream
    database_adlist_status "${adlistID}" "1"
  fi
}

# Parse a downloaded or cached list into the temporary gravity database
gravity_ParseList() {
  local gravity_type="${1}" saveLocation="${2}" adlistID="${3}" url="${4}"

  if ! pihole-FTL "${gravity_type}" parseList "${saveLocation}" "${gravityTEMPfile}" "${adlistID}" "${url}"; then
    echo -e "  ${CROSS} Unable to parse list ${saveLocation}"
    gravity_Cleanup "error"
  fi
}

# Download specified URL and perform checks on HTTP status and file content
gravity_DownloadBlocklistFromUrl() {
  local url="${1}" adlistID="${2}" saveLocation="${3}" compression="${4}" gravity_type="${5}" domain="${6}"
  local listCurlBuffer etagTmpFile="" str curlVersion curlOutput httpCode curlErrorMsg="" curlExitCode="" curlOutputFormat=""
  local success="" ip dig_output file_path ip_addr port url_host blocked=false download=true
  # customUpstreamResolver is an array so the --resolve option is passed to curl as exactly two arguments
  local customUpstreamResolver=()
  # modifiedOptions is an array to store all the options used to check if the adlist has been changed upstream
  local modifiedOptions=()

  # Create temp file to store content on disk instead of RAM
  # Create a temporary file with random filename with '.phgpb' suffix.
  # Note: '--suffix' requires GNU mktemp (coreutils), which is not pre-installed on Alpine, but it is installed as Pi-hole dependency.
  listCurlBuffer=$(mktemp -p "${GRAVITY_TMPDIR}" --suffix=".phgpb")

  # For all remote files, we try to determine if the file has changed to skip
  # downloading them whenever possible.
  if [[ ${url} != "file"* ]]; then
    # Use the HTTP ETag header to determine if the file has changed if supported
    # by curl. Using ETags is supported by raw.githubusercontent.com URLs.
    if [[ "${etag_support}" == true ]]; then
      # Save HTTP ETag to a temporary file. An ETag is a caching related header,
      # usually returned in a response. If no ETag is sent by the server, an empty
      # file is created and can later be used consistently.
      # curl saves it before the transfer is complete, so it is only moved next to
      # the cached list together with the list it belongs to.
      etagTmpFile=$(mktemp -p "${GRAVITY_TMPDIR}" --suffix=".etag.phgpb")
      modifiedOptions+=("--etag-save" "${etagTmpFile}")

      # "Not modified" is only useful if we still have the list
      if [[ -s "${saveLocation}" && -s "${saveLocation}.etag" && -r "${saveLocation}.etag" ]]; then
        # This option makes a conditional HTTP request for the specific ETag read
        # from the given file by sending a custom If-None-Match header using the
        # stored ETag. This way, the server will only send the file if it has
        # changed since the last request.
        modifiedOptions+=("--etag-compare" "${saveLocation}.etag")
      fi
    fi

    # Add If-Modified-Since header to the request if we did already download the
    # file once. With an ETag, only the ETag decides: curl also discards a new
    # list if its Last-Modified date is older than our file
    if [[ "${forceDelete:-}" != true && -s "${saveLocation}" && ! -s "${saveLocation}.etag" ]]; then
      # Request a file that has been modified later than the given time and
      # date. We provide a file here which makes curl use the modification
      # timestamp (mtime) of this file.
      # Interstingly, this option is not supported by raw.githubusercontent.com
      # URLs, however, it is still supported by many older web servers which may
      # not support the HTTP ETag method so we keep it as a fallback.
      modifiedOptions+=("-z" "${saveLocation}")
    fi
  fi

  str="Status:"
  echo -ne "  ${INFO} ${str} Pending..."
  blocked=false
  # Check if this domain is blocked by Pi-hole but only if the domain is not a
  # local file or empty
  if [[ ${url} != "file"* ]] && [[ -n "${domain}" ]]; then
    case $(getFTLConfigValue dns.blocking.mode) in
    "IP_NODATA_AAAA" | "IP")
      # Get IP address of this domain
      ip="$(dig "${domain}" +short)"
      # Check if this IP matches any IP of the system
      if [[ -n "${ip}" && $(grep -Ec "inet(|6) ${ip}" <<<"$(ip a)") -gt 0 ]]; then
        blocked=true
      fi
      ;;
    "NX")
      # IP addresses and names only this host knows do not exist in DNS, either.
      # FTL marks its reply for a blocked domain
      if [[ $(dig "${domain}" | grep "EDE: 15 " -c) -ge 1 ]]; then
        blocked=true
      fi
      ;;
    "NODATA")
      if [[ $(dig "${domain}" | grep "NOERROR" -c) -ge 1 ]] && [[ -z $(dig +short "${domain}") ]]; then
        blocked=true
      fi
      ;;
    "NULL" | *)
      # Match the whole line literally: the answer may include RRSIG records,
      # whose timestamps can match "0.0.0.0" when used as a regex
      if [[ $(dig "${domain}" +short | grep -cxF "0.0.0.0") -ge 1 ]]; then
        blocked=true
      fi
      ;;
    esac

    if [[ "${blocked}" == true ]]; then
      # Isolate the upstream servers from a string like
      # [ 1.2.3.4#1234, tls://dns.example.com@5.6.7.8#5678, ... ]
      local upstream upstreams entry
      upstream="$(getFTLConfigValue dns.upstreams)"
      upstream="${upstream#"["}"
      IFS=$', \t' read -ra upstreams <<<"${upstream%"]"}"

      # Use the first plain one, or the first one if all are encrypted
      upstream="${upstreams[0]}"
      for entry in "${upstreams[@]}"; do
        if [[ "${entry}" != *"://"* ]]; then
          upstream="${entry}"
          break
        fi
      done

      # Get IP address and port of this upstream server
      local server="${upstream#*://}" upstreamCA
      local digOptions=()
      if [[ "${upstream}" == *"://"* ]]; then
        # Ask an encrypted server over TLS, too. dig does not support QUIC, so
        # DoH3 and DoQ servers are asked for DoH and DoT on the same port
        case "${upstream}" in
        "https://"* | "h3://"*)
          port=443
          if [[ "${server}" == *"/"* ]]; then
            digOptions+=("+https=/${server#*/}")
          else
            digOptions+=("+https=/dns-query")
          fi
          server="${server%%/*}"
          ;;
        *)
          port=853
          digOptions+=("+tls")
          ;;
        esac
        # Verify the certificate for the name in front of the "@", if there is one
        ip_addr="${server%%[@#]*}"
        ip_addr="${ip_addr#"["}"
        upstreamCA="$(getFTLConfigValue dns.upstreamCA)"
        digOptions+=("+tls-ca${upstreamCA:+=${upstreamCA}}" "+tls-hostname=${ip_addr%"]"}")
        server="${server#*@}"
      else
        port=53
      fi
      if [[ "${server}" == *"#"* ]]; then
        port="${server#*#}"
      fi
      ip_addr="${server%%#*}"
      ip_addr="${ip_addr#"["}"
      ip_addr="${ip_addr%"]"}"
      echo -e "${OVER}  ${CROSS} ${str} ${domain} is blocked by one of your lists. Using DNS server ${upstream} instead"
      # Do not pipe dig into another command: its exit status would be lost, and
      # with +short dig prints errors such as ";; no servers could be reached" to stdout
      ip=""
      if dig_output=$(dig "@${ip_addr}" -p "${port}" +short "${digOptions[@]}" "${domain}"); then
        # The last line holds the address, earlier lines may be CNAMEs
        ip="${dig_output##*$'\n'}"
      fi
      if [[ ! "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        echo -e "  ${CROSS} ${str} Unable to resolve ${domain} using DNS server ${upstream}"
        download=false
      else
        # curl only uses the address if the port matches the one of the URL
        url_host="${url#*://}"
        url_host="${url_host%%[/?#]*}"
        if [[ "${url_host##*@}" =~ :([0-9]+)$ ]]; then
          port="${BASH_REMATCH[1]}"
        elif [[ "${url}" == "https://"* ]]; then
          port=443
        else
          port=80
        fi
        echo -ne "  ${INFO} ${str} Pending..."
        customUpstreamResolver=(--resolve "${domain}:${port}:${ip}")
      fi
    fi
  fi

  # If we "download" a local file (file://), verify read access before using it.
  # When invoked as root gravity drops down to the 'pihole' user, matching FTL's
  # runtime user and its file access. The target must resolve to a regular file
  # and be readable by the evaluated user.
  if [[ "${url}" == "file:/"* ]]; then
    # Strip the scheme and an empty authority: file:///path and file:/path both give /path
    file_path="${url#file:}"
    file_path="${file_path#//}"
    # Check if the file exists and is a regular file (i.e. not a socket, fifo, tty, block). Might still be a symlink.
    if [[ ! -f ${file_path} ]]; then
        # Output that the file does not exist
        echo -e "${OVER}  ${CROSS} ${file_path} does not exist"
        download=false
    else
        if [[ -r "${file_path}" ]]; then
            # Output that we are using the local file
            echo -e "${OVER}  ${INFO} Using local file ${file_path}"
        else
            # Output that the file is not readable by the current user
            echo -e "${OVER}  ${CROSS} Cannot read file (current user '$(id -un)' lacks read permission)"
            download=false
        fi
    fi
  fi

  # Check for allowed protocols
  if [[ ${url} != "http"* && ${url} != "https"* && ${url} != "file"* && ${url} != "ftp"* && ${url} != "ftps"* && ${url} != "sftp"* ]]; then
    echo -e "${OVER}  ${CROSS} ${str} Invalid protocol specified. Ignoring list."
    echo -e "      Ensure your URL starts with a valid protocol like http:// , https:// or file:// ."
    download=false
  fi

  if [[ "${download}" == true ]]; then
    # Define the generic error message
    curlOutputFormat='%{http_code};No message available. Non supported curl version.'

    # Get the current installed curl version.
    curlVersion=$(curl --version | awk '{print $2;exit}')

    # Check if the installed curl version supports the "-w %{errormsg}" option.
    # The minimum curl version supporting this option is 7.75.0.
    # (https://github.com/pi-hole/pi-hole/pull/6605#discussion_r3112153347)
    #
    # We use "awk" to compare versions by subtracting 7.75 from the version number.
    # If the result is greater than or equal to zero, the option is supported.
    # (see https://github.com/pi-hole/pi-hole/issues/6615)
    #
    # Notes:
    # - Use parameter expansion to get only Major and Minor version parts (containing only one dot).
    # - The comparison result will be true or false. We use it as exit code.
    # - awk considers "true=1". We negate the comparison to exit with "0" when a desired version is found.
    if echo "${curlVersion%.*}" | awk '{exit !($1 - 7.75 >= 0)}'; then
        # Use the error message returned by curl
        curlOutputFormat='%{http_code};%{errormsg}'
    fi

    # This command will output the HTTP code and an error message, if available.
    # Error messages are suppressed by "-s" option.
    # By default curl returns exitcode=0 even an HTTP code happens (403, 404, 500, etc). To fix
    # this, we use the "--fail" option to force curl to return a non-zero exit code.
    # If curl version is older than 7.75.0, curl can't generate the errormsg output. In this case,
    # a generic message is returned.
    if [[ ${url} == "file"* ]]; then
      # Read local files as the user whose access was checked above, curl would
      # resolve the URL path on its own and possibly open a different file
      if [[ -n "${file_path}" ]]; then
        # Gravity runs as a non-root user, so a plain cat is sufficient.
        # An incomplete copy is emptied, so it counts as failed.
        cat -- "${file_path}" >"${listCurlBuffer}" || : >"${listCurlBuffer}"
      fi
    else
      curlOutput=$(curl --connect-timeout ${curl_connect_timeout} --speed-limit 1 --speed-time ${curl_stall_timeout} -s --fail -L ${compression:+${compression}} "${customUpstreamResolver[@]}" "${modifiedOptions[@]}" -w "${curlOutputFormat}" "${url}" -o "${listCurlBuffer}")
      curlExitCode="$?"
    fi


    # Retrieve http_code and errormsg values, returned by curl command
    IFS=";" read -r httpCode curlErrorMsg <<<"${curlOutput}"

    case ${url} in
    # Did we "download" a local file?
    "file"*)
      if [[ -s "${listCurlBuffer}" ]]; then
        echo -e "${OVER}  ${TICK} ${str} Retrieval successful"
        success=true
      else
        echo -e "${OVER}  ${CROSS} ${str} Retrieval failed / empty list"
      fi
      ;;
    # Did we "download" a remote file?
    *)
      # Use the exit code to determine if curl was successful or not.
      # Use HTTP code only to select the correct error message.
      if [[ "${curlExitCode}" == "0" ]]; then
        case "${httpCode}" in
          "200") echo -e "${OVER}  ${TICK} ${str} Retrieval successful" ;;
          "304") echo -e "${OVER}  ${TICK} ${str} No changes detected"  ;;
          *) echo -e "${OVER}  ${TICK} ${str} Success (http_code=${COL_CYAN}${httpCode}${COL_NC})"  ;;
        esac
        success=true
      else
        case "${httpCode}" in
          "403") echo -e "${OVER}  ${CROSS} ${str} Forbidden" ;;
          "404") echo -e "${OVER}  ${CROSS} ${str} Not found" ;;
          "408") echo -e "${OVER}  ${CROSS} ${str} Time-out" ;;
          "451") echo -e "${OVER}  ${CROSS} ${str} Unavailable For Legal Reasons" ;;
          "500") echo -e "${OVER}  ${CROSS} ${str} Internal Server Error" ;;
          "504") echo -e "${OVER}  ${CROSS} ${str} Connection Timed Out (Gateway)" ;;
          "521") echo -e "${OVER}  ${CROSS} ${str} Web Server Is Down (Cloudflare)" ;;
          "522") echo -e "${OVER}  ${CROSS} ${str} Connection Timed Out (Cloudflare)" ;;
          *) echo -e "${OVER}  ${CROSS} ${str} Retrieval failed (exit_code=${COL_CYAN}${curlExitCode}${COL_NC} Msg: ${COL_CYAN}${curlErrorMsg}${COL_NC})" ;;
        esac
      fi
      ;;
    esac
  fi

  local done="false"
  # Determine if the blocklist was downloaded and saved correctly
  if [[ "${success}" == true ]]; then
    if [[ "${httpCode}" == "304" && -s "${saveLocation}" && -r "${saveLocation}" ]]; then
      # Set list status to "unchanged/cached"
      database_adlist_status "${adlistID}" "2"
      # Add domains to database table file
      gravity_ParseList "${gravity_type}" "${saveLocation}" "${adlistID}" "${url}"
      done="true"
    # Check if $listCurlBuffer is a zero length file
    elif [[ ! -s "${listCurlBuffer}" ]]; then
      # Fall back to previously cached list if $listCurlBuffer is empty
      echo -e "  ${INFO} Received empty file"
    # Move the downloaded list to the final location. The cached list is only
    # replaced once the new one is complete, e.g., when the disk is full.
    # Without -f, mv would ask on a terminal if the cached list is not writable
    elif mv "${listCurlBuffer}" "${saveLocation}.new" && mv -f "${saveLocation}.new" "${saveLocation}"; then
      # The ETag belongs to this list
      if [[ -f "${etagTmpFile}" ]]; then
        mv -f "${etagTmpFile}" "${saveLocation}.etag"
      else
        rm -f "${saveLocation}.etag"
      fi
      # Ensure the file has the correct permissions
      fix_owner_permissions "${saveLocation}"
      # Compare lists if they are identical
      compareLists "${adlistID}" "${saveLocation}"
      # Set permissions for the *.etag file
      if [[ -f "${saveLocation}.etag" ]]; then
          fix_owner_permissions "${saveLocation}.etag"
      fi
      # Add domains to database table file
      gravity_ParseList "${gravity_type}" "${saveLocation}" "${adlistID}" "${url}"
      done="true"
    else
      echo -e "  ${CROSS} Unable to save the list to ${saveLocation}"
      rm -f "${saveLocation}.new"
    fi
  fi

  # Do we need to fall back to a cached list (if available)?
  if [[ "${done}" != "true" ]]; then
    # Determine if cached list has read permission
    if [[ -r "${saveLocation}" ]]; then
      echo -e "  ${CROSS} List download failed: ${COL_GREEN}using previously cached list${COL_NC}"
      # Set list status to "download-failed/cached"
      database_adlist_status "${adlistID}" "3"
      # Add domains to database table file
      gravity_ParseList "${gravity_type}" "${saveLocation}" "${adlistID}" "${url}"
    else
      echo -e "  ${CROSS} List download failed: ${COL_RED}no cached list available${COL_NC}"
      # Manually reset these two numbers because we do not call parseList here
      database_adlist_number "${adlistID}" 0 0
      database_adlist_status "${adlistID}" "4"
    fi
  fi

  # Remove the temporary ETag file if it was not moved to its final location
  if [[ -n "${etagTmpFile}" ]]; then
    rm -f "${etagTmpFile}"
  fi
}

# Report number of entries in a table
gravity_Table_Count() {
  local table="${1}"
  local str="${2}"
  local num
  num="$(pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "SELECT COUNT(*) FROM ${table};")"
  if [[ "${table}" == "gravity" || "${table}" == "antigravity" ]]; then
    local unique
    unique="$(pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "SELECT COUNT(*) FROM (SELECT DISTINCT domain FROM ${table});")"
    echo -e "  ${INFO} Number of ${str}: ${num} (${COL_BOLD}${unique} unique domains${COL_NC})"
    pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "INSERT OR REPLACE INTO info (property,value) VALUES ('${table}_count',${unique});"
  else
    echo -e "  ${INFO} Number of ${str}: ${num}"
  fi
}

# Output count of denied and allowed domains and regex filters
gravity_ShowCount() {
  # Here we use the table "gravity" instead of the view "vw_gravity" for speed.
  # It's safe to replace it here, because right after a gravity run both will show the exactly same number of domains.
  echo ""
  gravity_Table_Count "gravity" "gravity domains"
  gravity_Table_Count "antigravity" "antigravity domains"
  local counts exact_denied regex_denied exact_allowed regex_allowed
  counts="$(pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "
    SELECT COUNT(*) FILTER (WHERE type = 1),
           COUNT(*) FILTER (WHERE type = 3),
           COUNT(*) FILTER (WHERE type = 0),
           COUNT(*) FILTER (WHERE type = 2)
    FROM domainlist
    WHERE enabled = 1;
  ")"
  IFS='|' read -r exact_denied regex_denied exact_allowed regex_allowed <<< "${counts}"
  echo -e "  ${INFO} Number of exact denied domains: ${exact_denied}"
  echo -e "  ${INFO} Number of regex denied filters: ${regex_denied}"
  echo -e "  ${INFO} Number of exact allowed domains: ${exact_allowed}"
  echo -e "  ${INFO} Number of regex allowed filters: ${regex_allowed}"
  echo ""
}

# Trap Ctrl-C
gravity_Trap() {
  trap '{ echo -e "\\n\\n  ${INFO} ${COL_RED}User-abort detected${COL_NC}"; gravity_Cleanup "error"; }' INT
}

# Clean up after Gravity upon exit or cancellation
gravity_Cleanup() {
  local error="${1:-}"

  str="Cleaning up stray matter"
  echo -ne "  ${INFO} ${str}..."

  # Delete tmp content generated by Gravity
  rm -f "${piholeDir}"/pihole.*.txt 2>/dev/null
  # listCurlBuffer location
  rm -f "${GRAVITY_TMPDIR}"/*.phgpb 2>/dev/null
  # list to database parsing location
  rm -f "${GRAVITY_TMPDIR}"/*.gravity 2>/dev/null

  # Ensure this function only runs when gravity_DownloadBlocklists() has completed
  if [[ "${DownloadBlocklists_done:-}" == true ]]; then
    # Remove any unused .domains/.etag/.sha files
    for file in "${listsCacheDir}"/*."${domainsExtension}"; do
      # If list is not in active array, then remove it and all associated files
      if [[ "${activeDomains[*]}" != *"${file}"* ]]; then
        rm -f "${file}"* 2>/dev/null ||
          echo -e "  ${CROSS} Failed to remove ${file##*/}"
      fi
    done
  fi
  # Delete the temporary gravity database if it still exists (e.g. in case of early exit due to error or user abort)
  rm -f "${gravityTEMPfile}" 2>/dev/null

  echo -e "${OVER}  ${TICK} ${str}"

  # Print Pi-hole status if an error occurred
  if [[ -n "${error}" ]]; then
    "${PIHOLE_COMMAND}" status
    exit 1
  fi
}

database_recovery() {
  local result
  local str="Checking integrity of existing gravity database (this can take a while)"
  local option="${1}"
  local recoverySQL="${gravityDBfile}.recovery.sql"
  trap 'rm -f "${recoverySQL}"' RETURN
  echo -ne "  ${INFO} ${str}..."
  result="$(pihole-FTL sqlite3 -ni "${gravityDBfile}" "PRAGMA integrity_check" 2>&1)"

  if [[ ${result} = "ok" ]]; then
    echo -e "${OVER}  ${TICK} ${str} - no errors found"

    str="Checking foreign keys of existing gravity database (this can take a while)"
    echo -ne "  ${INFO} ${str}..."
    unset result
    # Domains of a deleted list stay in gravity and antigravity until the next run
    result="$(pihole-FTL sqlite3 -ni "${gravityDBfile}" "SELECT * FROM pragma_foreign_key_check WHERE \"table\" NOT IN ('gravity','antigravity')" 2>&1)"
    if [[ -z ${result} ]]; then
      echo -e "${OVER}  ${TICK} ${str} - no errors found"
      if [[ "${option}" != "force" ]]; then
        return
      fi
    else
      echo -e "${OVER}  ${CROSS} ${str} - errors found:"
      while IFS= read -r line; do echo "  - ${line}"; done <<<"${result}"
    fi
  else
    echo -e "${OVER}  ${CROSS} ${str} - errors found:"
    while IFS= read -r line; do echo "  - ${line}"; done <<<"${result}"
  fi

  str="Trying to recover existing gravity database"
  echo -ne "  ${INFO} ${str}..."
  # We have to remove any possibly existing recovery database or this will fail
  rm -f "${gravityDBfile}.recovered" >/dev/null 2>&1
  # Stage .recover output to a temp file so each command's exit status can
  # be checked independently. Piping would hide a failing .recover because
  # bash reports the RHS exit status for the whole pipe.
  if pihole-FTL sqlite3 -ni "${gravityDBfile}" ".recover" > "${recoverySQL}"; then
    if result="$(pihole-FTL sqlite3 -ni "${gravityDBfile}.recovered" < "${recoverySQL}" 2>&1)"; then
      echo -e "${OVER}  ${TICK} ${str} - success"
      mv "${gravityDBfile}" "${gravityDBfile}.old"
      mv "${gravityDBfile}.recovered" "${gravityDBfile}"
      echo -ne " ${INFO} ${gravityDBfile} has been recovered"
      echo -ne " ${INFO} The old ${gravityDBfile} has been moved to ${gravityDBfile}.old"
    else
      echo -e "${OVER}  ${CROSS} ${str} - the following errors happened:"
      while IFS= read -r line; do echo "  - ${line}"; done <<<"${result}"
      echo -e "  ${CROSS} Recovery failed. Try \"pihole -g -r recreate\" instead."
      gravity_Cleanup "error"
    fi
  else
    echo -e "${OVER}  ${CROSS} ${str} - .recover command failed"
    echo -e "  ${CROSS} Recovery failed. Try \"pihole -g -r recreate\" instead."
    gravity_Cleanup "error"
  fi
  echo ""
}

gravity_optimize() {
    # The ANALYZE command gathers statistics about tables and indices and stores
    # the collected information in internal tables of the database where the
    # query optimizer can access the information and use it to help make better
    # query planning choices
    local str="Optimizing database"
    echo -ne "  ${INFO} ${str}..."
    # A sample of 1000 rows per index records the same statistics as reading all of them
    output=$({ pihole-FTL sqlite3 -ni "${gravityTEMPfile}" "PRAGMA analysis_limit=1000; ANALYZE"; } 2>&1)
    status="$?"

    if [[ "${status}" -ne 0 ]]; then
        echo -e "\\n  ${CROSS} Unable to optimize database ${gravityTEMPfile}\\n"
        echo -e "  ${CROSS} ${output}\\n"
        gravity_Cleanup "error"
    else
        echo -e "${OVER}  ${TICK} ${str}"
    fi
}

# Function: timeit
# Description: Measures the execution time of a given command.
#
# Usage:
#   timeit <command>
#
# Parameters:
#   <command> - The command to be executed and timed.
#
# Returns:
#   The exit status of the executed command.
#
# Output:
#   If the 'timed' variable is set to true, prints the elapsed time in seconds
#   with millisecond precision.
#
# Example:
#   timeit ls -l
#
timeit(){
  local ts start_time end_time elapsed_time ret

  # Capture the start time
  ts="${EPOCHREALTIME/./}"
  start_time="${ts::-3}"

  # Execute the command passed as arguments
  "$@"
  ret=$?

  if [[ "${timed:-}" != true ]]; then
    return ${ret}
  fi

  # Capture the end time
  ts="${EPOCHREALTIME/./}"
  end_time="${ts::-3}"

  # Calculate the elapsed time
  elapsed_time=$((end_time - start_time))

  # Display the elapsed time
  printf "  %b--> took %d.%03d seconds%b\n" "${COL_BLUE}" $((elapsed_time / 1000)) $((elapsed_time % 1000)) "${COL_NC}"

  return ${ret}
}

# Replace a path with another in the .sha1 files of the lists cache directory.
# The paths are derived from files.gravity, which a web admin can set, so they
# are replaced as plain text: in a sed script, a "|" in them would end the
# substitution and could append any sed command (GHSA-vr2p-4hp8-g79m)
replace_in_sha1_files() {
  local old="${1}" new="${2}" file content
  for file in "${listsCacheDir}"/*.sha1; do
    [[ -f "${file}" ]] || continue
    content="$(<"${file}")"
    printf '%s\n' "${content//"${old}"/"${new}"}" >"${file}"
  done
}

migrate_to_listsCache_dir() {
  # If the ${listsCacheDir} directory already exists, this has been done before
  if [[ -d "${listsCacheDir}" ]]; then
    return
  fi

  # If not, we need to migrate the old files to the new directory
  mkdir -p "${listsCacheDir}" && chown pihole:pihole "${listsCacheDir}"

  local migrated=false

  # Move the old (pre v6) files to the new directory
  if mv "${piholeDir}"/list.* "${listsCacheDir}/" 2>/dev/null; then
    migrated=true
    # Update the list's paths in the corresponding .sha1 files to the new location
    replace_in_sha1_files "${piholeDir}/" "${listsCacheDir}/"
  fi

  # The cache directory used to live in ${piholeDir}, but follows gravity.db now.
  # If gravity.db is outside of ${piholeDir}, move the existing cache over
  local oldListsCacheDir="${piholeDir}/listsCache"
  if [[ "${oldListsCacheDir}" != "${listsCacheDir}" && -d "${oldListsCacheDir}" ]]; then
    if mv "${oldListsCacheDir}"/* "${listsCacheDir}/" 2>/dev/null; then
      migrated=true
      # The paths in the .sha1 files still point into the old cache directory
      replace_in_sha1_files "${oldListsCacheDir}/" "${listsCacheDir}/"
    fi
    # Remove the old directory, this only succeeds if it is empty
    rmdir "${oldListsCacheDir}" 2>/dev/null
  fi

  if [[ "${migrated}" == true ]]; then
    echo -e "  ${TICK} Migrated the list's cache directory to new location"
  fi
}

helpFunc() {
  echo "Usage: pihole -g
Update domains from adlists

Options:
  -f, --force          Force the download of all specified adlists
  -t, --timeit         Time the gravity update process
  -h, --help           Show this help dialog"
  exit 0
}

repairSelector() {
  case "$1" in
  "recover") recover_database=true ;;
  "recreate") recreate_database=true ;;
  *)
    echo "Usage: pihole -g -r {recover,recreate}
Attempt to repair gravity database

Available options:
  pihole -g -r recover        Try to recover a damaged gravity database file.
                              Pi-hole tries to restore as much as possible
                              from a corrupted gravity database.

  pihole -g -r recover force  Pi-hole will run the recovery process even when
                              no damage is detected. This option is meant to be
                              a last resort. Recovery is a fragile task
                              consuming a lot of resources and shouldn't be
                              performed unnecessarily.

  pihole -g -r recreate       Create a new gravity database file from scratch.
                              This will remove your existing gravity database
                              and create a new file from scratch."
    exit 0
    ;;
  esac
}

# Make sure only one gravity run works on the database at a time. Concurrent runs
# (e.g. the weekly cron job and a custom cron job or a manual "pihole -g") share
# the same temporary database file and swap gravity.db under each other, which
# can leave the new database without group assignments.
# A second run exits right away instead of waiting, like the API does for
# concurrent gravity runs. The lock is released automatically when this script exits.
gravity_lock() {
  local lockfile="${gravityDIR}/gravity.lock"

  if ! exec {gravity_lock_fd}>>"${lockfile}"; then
    echo -e "  ${CROSS} Unable to open lock file ${lockfile}"
    exit 1
  fi

  if ! flock -n "${gravity_lock_fd}"; then
    echo -e "  ${CROSS} Another gravity run is in progress, not starting a second one"
    exit 1
  fi
}

case "${1:-}" in
  "-h" | "--help") ;;
  *) gravity_lock ;;
esac

for var in "$@"; do
  case "${var}" in
  "-f" | "--force") forceDelete=true ;;
  "-t" | "--timeit") timed=true ;;
  "-r" | "--repair") repairSelector "$3" ;;
  "-u" | "--upgrade")
    upgrade_gravityDB "${gravityDBfile}"
    exit 0 ;;
  "-n" | "--newdb")
    create_or_update_database
    exit 0 ;;
  "-a" | "--addadlist")
    shift  # Remove the --addadlist flag
    database_adlist_table_from_array "$@"
    exit 0 ;;
  "-h" | "--help") helpFunc ;;
  esac
done

# Check if DNS is available, no need to do any database manipulation if we're not able to download adlists
timeit gravity_CheckDNSResolutionAvailable

# Remove OLD (backup) gravity file, if it exists
if [[ -f "${gravityOLDfile}" ]]; then
  rm -f "${gravityOLDfile}"
fi

# Trap Ctrl-C
gravity_Trap

if [[ "${recreate_database:-}" == true ]]; then
  str="Recreating gravity database from scratch"
  echo -ne "${INFO} ${str}..."
  rm -f "${gravityDBfile}"
  echo -e "${OVER}  ${TICK} ${str}"
fi

if [[ "${recover_database:-}" == true ]]; then
  timeit database_recovery "$4" || exit 1
fi

# Migrate scattered list files to the new cache directory
migrate_to_listsCache_dir

# Create or update gravity database
if ! timeit create_or_update_database; then
  echo -e "   ${CROSS} Unable to create/update gravity database. Please contact support."
  gravity_Cleanup "error"
fi

if [[ "${forceDelete:-}" == true ]]; then
  str="Forcing the download of all lists"
  echo -ne "  ${INFO} ${str}..."

  # Keep the lists themselves, they are used if a download fails
  rm -f "${listsCacheDir}"/list.*.etag "${listsCacheDir}"/list.*.sha1 2>/dev/null || true
  echo -e "${OVER}  ${TICK} ${str}"
fi

# Gravity downloads blocklists next
gravity_DownloadBlocklists

# Update gravity timestamp
update_gravity_timestamp

# Ensure proper permissions are set for the database
fix_owner_permissions "${gravityTEMPfile}"

# Build the tree
timeit gravity_build_tree gravity
timeit gravity_build_tree antigravity

# Compute numbers to be displayed (do this after building the tree to get the
# numbers quickly from the tree instead of having to scan the whole database)
timeit gravity_ShowCount

# Optimize the database
timeit gravity_optimize

# Migrate rest of the data from old to new database
# IMPORTANT: Swapping the databases must be the last step before the cleanup
if ! timeit gravity_swap_databases; then
  echo -e "   ${CROSS} Unable to create database. Please contact support."
  gravity_Cleanup "error"
fi

timeit gravity_Cleanup
echo ""

echo "  ${TICK} Done."

# "${PIHOLE_COMMAND}" status
