# shellcheck shell=bash
# Helpers to keep CI build products as assets of a GitHub release (sourced, not executed).
# Needs REPO (owner/name), RELEASE_TAG and, for uploads, GITHUB_TOKEN.

API_URL=https://api.github.com/repos/${REPO}
DOWNLOAD_URL=https://github.com/${REPO}/releases/download/${RELEASE_TAG}

github_api() { # method path [curl args...]
    local method=$1 path=$2
    shift 2
    curl -sS --fail-with-body -X "${method}" \
        -H "Authorization: Bearer ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$@" "${path}"
}

release_id() { # prints the id of the release, creates it if needed
    local json
    if json=$(github_api GET "${API_URL}/releases/tags/${RELEASE_TAG}" 2>/dev/null); then
        python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<< "${json}"
        return
    fi
    echo "creating release ${RELEASE_TAG}" >&2
    github_api POST "${API_URL}/releases" \
        -d "{\"tag_name\": \"${RELEASE_TAG}\", \"name\": \"macOS build dependencies (CI)\", \"prerelease\": true, \"body\": \"Qt and other dependencies for the macOS build, built by ci/build_macos_qt5.sh and ci/build_macos_deps.sh.\"}" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'
}

delete_assets() { # release_id mode name [keep_prefix] – mode "exact": the asset called name,
                 # mode "prefix": all assets whose name starts with name, except those starting with keep_prefix
    local id=$1 mode=$2 name=$3 keep=${4:-} asset
    for asset in $(github_api GET "${API_URL}/releases/${id}/assets?per_page=100" \
        | python3 -c '
import json, sys
mode, name, keep = sys.argv[1:4]
for a in json.load(sys.stdin):
    if (a["name"] == name if mode == "exact" else a["name"].startswith(name) and not (keep and a["name"].startswith(keep))):
        print(a["id"])' "${mode}" "${name}" "${keep}"); do
        github_api DELETE "${API_URL}/releases/assets/${asset}" >/dev/null
    done
}

upload_asset() { # release_id file – replaces an existing asset of the same name
    local id=$1 file=$2 name
    name=$(basename "${file}")
    delete_assets "${id}" exact "${name}"
    echo "uploading ${name} ($(du -h "${file}" | cut -f1))"
    github_api POST "https://uploads.github.com/repos/${REPO}/releases/${id}/assets?name=${name}" \
        -H "Content-Type: application/octet-stream" -T "${file}" >/dev/null
}

download_asset() { # name destination – public, no token needed
    curl -sS --fail -L --retry 3 -o "$2" "${DOWNLOAD_URL}/$1"
}

asset_exists() { # name – public, no token needed
    curl -sS --fail -L -I -o /dev/null "${DOWNLOAD_URL}/$1" 2>/dev/null
}
