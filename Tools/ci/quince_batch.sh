#!/usr/bin/env bash
# Installed as go.sh in a private job copy. Keep the receipt on the outer command.
set -euo pipefail
read -r route kind < placement
host=$(hostname)
mkdir -p out
if [[ $route == shared ]]; then
    read -r alternate tag digest < netcup
fi
if [[ $host == hetzner2 ]]; then
    server=hetzner2
elif [[ $route == shared && $host == "$alternate" ]]; then
    server=netcup
else
    echo "Unexpected batch host" >&2
    exit 1
fi
printf '%s\n' "$server" > out/server
case $kind in
    train)
        if [[ $server == netcup ]]; then
            now=$(date -u +%H%M)
            [[ $now =~ ^[0-9]{4}$ ]]
            (( 10#$now >= 500 && 10#$now < 1555 ))
        fi
        budget=59m ;;
    picked) budget=29m ;;
    *) exit 2 ;;
esac
if [[ $route == shared ]]; then
    [[ $(docker image inspect --format '{{.Id}}' "$tag") == "$digest" ]]
    export IMG="$digest"
fi
exec timeout -k 30s "$budget" bash ./suite.sh "$@"
