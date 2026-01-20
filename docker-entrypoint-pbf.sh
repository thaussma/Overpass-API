#!/bin/bash

set -eo pipefail
shopt -s nullglob

OVERPASS_META=${OVERPASS_META:-no}
OVERPASS_MODE=${OVERPASS_MODE:-clone}
OVERPASS_COMPRESSION=${OVERPASS_COMPRESSION:-gz}
OVERPASS_FLUSH_SIZE=${OVERPASS_FLUSH_SIZE:-16}
OVERPASS_CLONE_SOURCE=${OVERPASS_CLONE_SOURCE:-https://dev.overpass-api.de/api_drolbr/}

# New: prefer an already-downloaded file inside the container (usually bind-mounted)
OVERPASS_PLANET_FILE=${OVERPASS_PLANET_FILE:-}
# New: keep downloaded planet file after init (does NOT affect OVERPASS_PLANET_FILE)
OVERPASS_KEEP_DOWNLOADED_PLANET_FILE=${OVERPASS_KEEP_DOWNLOADED_PLANET_FILE:-false}
# New: periodic init log heartbeat (seconds). 0 disables.
OVERPASS_INIT_LOG_INTERVAL=${OVERPASS_INIT_LOG_INTERVAL:-300}

# this is used by other processes, so needs to be exported
export OVERPASS_MAX_TIMEOUT=${OVERPASS_MAX_TIMEOUT:-1000s}

if [[ "$OVERPASS_META" == "attic" ]]; then
	META="--keep-attic"
elif [[ "${OVERPASS_META}" == "yes" ]]; then
	META="--meta"
else
	META=""
fi

for f in /docker-entrypoint-initdb.d/*; do
	case "$f" in
	*.sh)
		if [[ -x "$f" ]]; then
			echo "$0: running $f"
			"$f"
		else
			echo "$0: sourcing $f"
			# shellcheck disable=SC1090 # ignore SC1090 (unable to follow file) because they are dynamically provided
			. "$f"
		fi
		;;
	*) echo "$0: ignoring $f" ;;
	esac
	echo

done

heartbeat() {
	local start_ts
	start_ts=$(date +%s)
	while true; do
		sleep "${OVERPASS_INIT_LOG_INTERVAL}" || true
		local now_ts elapsed
		now_ts=$(date +%s)
		elapsed=$((now_ts - start_ts))
		echo "[init] still working... elapsed=${elapsed}s"
		# Keep this lightweight (avoid recursive du walks)
		df -h /db || true
		free -h || true
	done
}

url_basename() {
	# Strip query/fragment then take basename
	local u="$1"
	u="${u%%\#*}"
	u="${u%%\?*}"
	local b
	b=$(basename "$u")
	# Fallback if URL ends with / or basename is empty
	if [[ -z "$b" || "$b" == "/" || "$b" == "." ]]; then
		echo "planet.osm.pbf"
	else
		echo "$b"
	fi
}

if [[ ! -f /db/init_done ]]; then
	echo "No database directory. Initializing"
	touch /db/changes.log
	mkdir -p /db/diffs

	if [[ "${USE_OAUTH_COOKIE_CLIENT}" = "yes" ]]; then
		/app/venv/bin/python /app/bin/oauth_cookie_client.py -o /db/cookie.jar -s /secrets/oauth-settings.json --format netscape
		# necessary to add newline at the end as oauth_cookie_client doesn't do that
		echo >>/db/cookie.jar
	else
		echo "# Netscape HTTP Cookie File" >/db/cookie.jar
		echo "${OVERPASS_COOKIE_JAR_CONTENTS}" >>/db/cookie.jar
	fi
	chown -R overpass:overpass /db/cookie.jar /db/changes.log /db/diffs

	if [[ "$OVERPASS_MODE" = "clone" ]]; then
		(
			mkdir -p /db/db &&
				/app/bin/download_clone.sh --db-dir=/db/db --source="${OVERPASS_CLONE_SOURCE}" --meta="${OVERPASS_META}" &&
				cp /db/db/replicate_id /db/replicate_id &&
				cp -r /app/etc/rules /db/db &&
				chown -R overpass:overpass /db/db /db/diffs /db/changes.log /db/cookie.jar /db/replicate_id &&
				touch /db/init_done
		) || (
			echo "Failed to clone overpass repository"
			exit 1
		)
		if [[ "${OVERPASS_STOP_AFTER_INIT}" == "false" ]]; then
			echo "Overpass container ready to receive requests"
		else
			echo "Overpass container initialization complete. Exiting."
			exit 0
		fi
	fi

	if [[ "$OVERPASS_MODE" = "init" ]]; then
		PLANET_PATH=""
		DOWNLOADED_PLANET_FILE=false
		DOWNLOADED_PATH=""

		if [[ -n "${OVERPASS_PLANET_FILE}" ]]; then
			if [[ ! -s "${OVERPASS_PLANET_FILE}" ]]; then
				echo "OVERPASS_PLANET_FILE is set but file is missing/empty: ${OVERPASS_PLANET_FILE}"
				exit 1
			fi
			PLANET_PATH="${OVERPASS_PLANET_FILE}"
		else
			if [[ -z "${OVERPASS_PLANET_URL}" ]]; then
				echo "No OVERPASS_PLANET_FILE and no OVERPASS_PLANET_URL set. Can't init."
				exit 1
			fi

			# Support file:// URLs as a direct local file reference (no download/copy)
			if [[ "${OVERPASS_PLANET_URL}" == file://* ]]; then
				LOCAL_PATH="${OVERPASS_PLANET_URL#file://}"
				if [[ -s "${LOCAL_PATH}" ]]; then
					PLANET_PATH="${LOCAL_PATH}"
				else
					echo "file:// URL points to missing/empty file: ${LOCAL_PATH}"
					exit 1
				fi
			else
				BASENAME=$(url_basename "${OVERPASS_PLANET_URL}")
				DOWNLOADED_PATH="/db/${BASENAME}"

				CURL_STATUS_CODE=$(curl -L -b /db/cookie.jar -o "${DOWNLOADED_PATH}" -w "%{http_code}" "${OVERPASS_PLANET_URL}")
				# try again until it's allowed
				while [ "$CURL_STATUS_CODE" = "429" ]; do
					echo "Server responded with 429 Too many requests. Trying again in 5 minutes..."
					sleep 300
					CURL_STATUS_CODE=$(curl -L -b /db/cookie.jar -o "${DOWNLOADED_PATH}" -w "%{http_code}" "${OVERPASS_PLANET_URL}")
				done

				# for `file:///` scheme curl returns `000` HTTP status code (kept for backward compatibility)
				if [[ $CURL_STATUS_CODE = "200" || $CURL_STATUS_CODE = "000" ]]; then
					PLANET_PATH="${DOWNLOADED_PATH}"
					DOWNLOADED_PLANET_FILE=true
				elif [[ $CURL_STATUS_CODE = "403" ]]; then
					echo "Access denied when downloading planet file. Check OVERPASS_PLANET_URL and OVERPASS_COOKIE_JAR_CONTENTS or USE_OAUTH_COOKIE_CLIENT"
					cat /db/cookie.jar
					exit 1
				else
					echo "Failed to download planet file. HTTP status code: ${CURL_STATUS_CODE}"
					# Best-effort show the start of what we got
					head -c 512 "${DOWNLOADED_PATH}" || true
					exit 1
				fi
			fi
		fi

		export OVERPASS_PLANET_PATH="${PLANET_PATH}"

		(
			HB_PID=""
			cleanup_hb() {
				if [[ -n "${HB_PID}" ]]; then
					kill "${HB_PID}" 2>/dev/null || true
				fi
			}
			trap cleanup_hb EXIT

			# Backward-compat helper for preprocess snippets written for the original entrypoint.
			# Only create it if it doesn't already exist.
			SYMLINK_CREATED=false
			if [[ -n "${OVERPASS_PLANET_PREPROCESS:+x}" ]]; then
				if [[ ! -e /db/planet.osm.bz2 ]]; then
					ln -sf "${PLANET_PATH}" /db/planet.osm.bz2
					SYMLINK_CREATED=true
				fi
				echo "Running preprocessing command: ${OVERPASS_PLANET_PREPROCESS}"
				eval "${OVERPASS_PLANET_PREPROCESS}"
				# Clean up symlink only if we created it and it is still a symlink.
				if [[ "${SYMLINK_CREATED}" == "true" && -L /db/planet.osm.bz2 ]]; then
					rm -f /db/planet.osm.bz2
				fi
			fi

			# PBF-only: validate input format from header (fast).
			FMT=$(osmium fileinfo -g file.format "${PLANET_PATH}" 2>/dev/null || true)
			if [[ "${FMT}" != "PBF" ]]; then
				echo "This entrypoint only supports PBF input. Got file.format='${FMT}' for: ${PLANET_PATH}"
				echo "Tip: bind-mount your PBF to e.g. /input/region.osm.pbf and set OVERPASS_PLANET_FILE=/input/region.osm.pbf"
				exit 1
			fi

			# Determine version timestamp. Prefer PBF replication timestamp header (fast).
			VERSION=$(osmium fileinfo -g header.option.osmosis_replication_timestamp "${PLANET_PATH}" 2>/dev/null || true)
			if [[ -z "${VERSION// /}" ]]; then
				echo "No osmosis_replication_timestamp in PBF header; computing data.timestamp.last by scanning file (slower)."
				VERSION=$(osmium fileinfo -e -g data.timestamp.last "${PLANET_PATH}")
			fi
			if [[ -z "${VERSION// /}" ]]; then
				echo "Failed to determine input timestamp (version)."
				exit 1
			fi

			mkdir -p /db/db
			chown -R overpass:overpass /db/db

			if [[ "${OVERPASS_INIT_LOG_INTERVAL}" != "0" ]]; then
				heartbeat &
				HB_PID=$!
			fi

			# Stream PBF -> XML -> update_database
			echo "Creating database from PBF (streaming XML): ${PLANET_PATH}"
			su -s /bin/bash overpass -c "osmium cat -f osm '${PLANET_PATH}' | /app/bin/update_database --db-dir=/db/db ${META} --version='${VERSION}' --compression-method='${OVERPASS_COMPRESSION}' --map-compression-method='${OVERPASS_COMPRESSION}' --flush-size='${OVERPASS_FLUSH_SIZE}'"

			echo "Database created. Now updating it."
			cp -r /app/etc/rules /db/db
			chown -R overpass:overpass /db/db /db/diffs /db/changes.log /db/cookie.jar
			echo "Updating"
			/app/bin/update_overpass.sh -O "${PLANET_PATH}"

			if [[ "${OVERPASS_USE_AREAS}" = "true" ]]; then
				echo "Generating areas..." && /app/bin/osm3s_query --progress --rules --db-dir=/db/db </db/db/rules/areas.osm3s
			fi

			touch /db/init_done

			# Remove only the downloaded planet file unless user asked to keep it.
			if [[ "${DOWNLOADED_PLANET_FILE}" == "true" && "${OVERPASS_KEEP_DOWNLOADED_PLANET_FILE}" != "true" ]]; then
				rm -f "${DOWNLOADED_PATH}" || true
			fi

			chown -R overpass:overpass /db/db /db/diffs /db/changes.log /db/cookie.jar /db/init_done || true
		) || (
			echo "Failed to process planet file"
			exit 1
		)

		if [[ "${OVERPASS_STOP_AFTER_INIT}" == "false" ]]; then
			echo "Overpass container ready to receive requests"
		else
			echo "Overpass container initialization complete. Exiting."
			exit 0
		fi
	fi
fi

# shellcheck disable=SC2016 # ignore SC2016 (variables within single quotes) as this is exactly what we want to do here
envsubst '${OVERPASS_MAX_TIMEOUT}' </etc/nginx/nginx.conf.template >/etc/nginx/nginx.conf

echo "Starting supervisord process"
exec /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf
