#!/usr/bin/env bash
# Run from the deployment checkout. Read-only, including when releases differ.
set -euo pipefail
umask 077

bd_bin=${BD:-bd}
server=$(docker compose exec -T dolt dolt version | awk '/^dolt version / {print $3}')
client=$("$bd_bin" version | awk '/^bd version / {print $3}')
[[ -n $server && -n $client ]] || { echo 'Unable to identify installed versions' >&2; exit 1; }

failed=0
compare_release() {
    local repo=$1 installed=$2 tag
    if ! tag=$(gh api "repos/$repo/releases/latest" --jq .tag_name); then
        echo "$repo installed $installed, upstream unavailable" >&2
        failed=1
        return
    fi
    printf '%s installed %s, upstream %s\n' "$repo" "$installed" "$tag"
    if [[ $installed != "${tag#v}" ]]; then
        echo "  Review dolt/README.md before updating."
        failed=1
    fi
}
compare_release dolthub/dolt "$server"
compare_release gastownhall/beads "$client"

sql() { docker compose exec -T dolt dolt sql -r csv -q "$1" </dev/null; }
databases=$(sql 'SHOW DATABASES;' | tail -n +2)
# Direct servers reject --database. Reuse the TLS endpoint with one workspace per DB.
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
checked=0
while IFS= read -r db; do
    case "$db" in mysql|information_schema|performance_schema|sys) continue ;; esac
    [[ $db =~ ^[[:alnum:]_-]+$ ]] || { echo 'Unexpected database name' >&2; exit 1; }
    version=$(sql "SELECT MAX(version) FROM \`$db\`.schema_migrations;" | tail -n 1)
    [[ $version =~ ^[0-9]+$ ]] || { echo "$db missing schema version" >&2; exit 1; }
    printf '%s schema %s, ' "$db" "$version"
    workspace="$scratch/project-$db"
    mkdir -p "$workspace/.beads"
    jq --arg db "$db" 'del(.project_id,.dolt_server_port) | .dolt_database=$db' \
        .beads/metadata.json > "$workspace/.beads/metadata.json"
    jq -er '.dolt_server_port // empty' .beads/metadata.json > "$workspace/.beads/dolt-server.port" ||
        cp .beads/dolt-server.port "$workspace/.beads/dolt-server.port"
    if (cd "$workspace" && "$bd_bin" --readonly list --limit 1 --json </dev/null >/dev/null); then
        echo 'client read OK'
    else
        echo 'client read failed'
        failed=1
    fi
    checked=$((checked + 1))
done <<< "$databases"
(( checked > 0 )) || { echo 'No project databases found' >&2; exit 1; }
exit "$failed"
