#!/usr/bin/env bash
set -euo pipefail

arch=${1:?architecture required}
image=${2:?image reference required}
reports=${3:?report directory required}
platform=linux/$arch
scanner=aquasec/trivy@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb
mkdir -p "$reports"
reports=$(realpath "$reports")
scan=(docker run --rm --network host -e http_proxy -e https_proxy -e no_proxy
    -v sena-image-audit-db:/root/.cache/trivy -v "$reports:/reports:ro")
if [[ $image == *@sha256:* ]]; then
    docker pull --platform "$platform" "$image" >/dev/null
    source=(--image-src remote --platform "$platform" "$image")
else
    archive=$(mktemp -d)
    trap 'rm -f "$archive/image.tar"; rmdir "$archive"' EXIT
    docker save -o "$archive/image.tar" "$image"
    scan+=(-v "$archive:/archive:ro")
    source=(--input /archive/image.tar)
fi
scan+=("$scanner")

docker run --rm --platform "$platform" --network none "$image" sh -ec '
    dpkg --compare-versions "$(dpkg-query -W libzstd1 | cut -f2)" ge "1.5.7+dfsg-1+deb13u1"
    mkdir -p /tmp/archive-check && cd /tmp/archive-check
    echo sena > fixture && 7z a -bd sample.7z fixture >/dev/null
    test "$(7z x -so sample.7z fixture)" = sena
    cd /app
    uvicorn main:app --host 127.0.0.1 --port 11451 >/tmp/smoke.log 2>&1 &
    pid=$!
    for i in $(seq 1 60); do
        if python -c "import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:11451/api/health\",timeout=2)" 2>/dev/null; then exit 0; fi
        kill -0 "$pid" || { cat /tmp/smoke.log; exit 1; }; sleep 1
    done
    exit 1'

"${scan[@]}" image --no-progress --format cyclonedx "${source[@]}" > "$reports/$arch.cdx.json"
"${scan[@]}" sbom --no-progress --scanners vuln --format json "/reports/$arch.cdx.json" > "$reports/$arch.vulnerabilities.json"
