# shellcheck shell=bash
# Download helpers for CI build products kept as assets of a GitHub release (sourced,
# not executed). Needs REPO (owner/name) and RELEASE_TAG. The assets are public, so no
# token is needed; uploads are done by AppVeyor’s GitHub deployment (.appveyor.yml).

DOWNLOAD_URL=https://github.com/${REPO}/releases/download/${RELEASE_TAG}

download_asset() { # name destination
    curl -sS --fail -L --retry 3 -o "$2" "${DOWNLOAD_URL}/$1"
}

asset_exists() { # name
    curl -sS --fail -L -I -o /dev/null "${DOWNLOAD_URL}/$1" 2>/dev/null
}
