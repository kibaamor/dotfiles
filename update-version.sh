#!/usr/bin/env bash

set -uo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$ROOT_DIR/home/.chezmoidata"
VERSIONS_FILE="$ROOT_DIR/home/.chezmoidata/versions.yaml"
CHECKSUMS_FILE="$ROOT_DIR/home/.chezmoidata/checksums.yaml"
CONFIG_TEMPLATE="$ROOT_DIR/home/.chezmoi.yaml.tmpl"
EXTERNALS_TEMPLATE="$ROOT_DIR/home/.chezmoiexternal.yaml.tmpl"
README_FILE="$ROOT_DIR/README.md"
export GH_PAGER=cat

targets=(
  linux/amd64
  linux/arm64
  darwin/amd64
  darwin/arm64
  windows/amd64
)

SKIP_VERSIONS=0
MAX_JOBS=8

while getopts "sj:h" opt; do
  case "$opt" in
    s) SKIP_VERSIONS=1 ;;
    j) MAX_JOBS="$OPTARG" ;;
    h)
      cat >&2 <<'USAGE'
Usage: ./update-version.sh [-s] [-j N]

Options:
  -s                    Skip GitHub API calls; reuse existing versions.yaml on disk.
  -j N                  Max concurrent jobs (default: 8).
  -h                    Show this help message.
USAGE
      exit 0
      ;;
    *)
      echo "usage: ./update-version.sh [-s] [-j N] [-h]" >&2
      exit 1
      ;;
  esac
done
shift $((OPTIND - 1))

if [[ ! "$MAX_JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: -j must be a positive integer: $MAX_JOBS" >&2
  exit 1
fi

declare -A NEW_VERSIONS=()
declare -A NEW_COMMITS=()
declare -A CHECKSUM_CACHE=()
declare -A NEW_CHECKSUMS=()
declare -A RESOURCE_GROUPS=()
declare -A RESOURCE_LABELS=()
declare -A VERSION_KEYS=()
declare -A COMMIT_KEYS=()
declare -A SEEN_RESOURCE_REPOS=()
declare -A STAGED_OUTPUTS=()
declare -A OUTPUT_BACKUPS=()
declare -A OUTPUT_EXISTED=()
declare -a VERSION_SPECS=()
declare -a COMMIT_SPECS=()
declare -a URLS=()
declare -a WORK_DIRS=()
RUNNING=0
SPAWN_FAILURES=0
STAGING_DIR=""
COMMIT_IN_PROGRESS=0

die() {
  echo "error: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

load_resource_catalog() {
  local catalog line type repo ref key group label
  local -a fields=()

  catalog="$(chezmoi --source "$ROOT_DIR" execute-template <<'TEMPLATE'
{{- define "validate_catalog_field" -}}
{{- if or (contains "\t" .value) (contains "\r" .value) (contains "\n" .value) -}}
{{- fail (printf "resource field %s contains a TSV separator" .name) -}}
{{- end -}}
{{- end -}}
{{- range .resources.releases -}}
{{- $label := "-" -}}
{{- with index . "label" -}}{{- $label = . -}}{{- end -}}
{{- template "validate_catalog_field" (dict "name" "release repo" "value" .repo) -}}
{{- template "validate_catalog_field" (dict "name" "release key" "value" .key) -}}
{{- template "validate_catalog_field" (dict "name" "release group" "value" .group) -}}
{{- template "validate_catalog_field" (dict "name" "release label" "value" $label) -}}
{{- printf "release\t%s\t-\t%s\t%s\t%s\n" .repo .key .group $label -}}
{{- end -}}
{{- range .resources.commits -}}
{{- template "validate_catalog_field" (dict "name" "commit repo" "value" .repo) -}}
{{- template "validate_catalog_field" (dict "name" "commit ref" "value" .ref) -}}
{{- template "validate_catalog_field" (dict "name" "commit key" "value" .key) -}}
{{- template "validate_catalog_field" (dict "name" "commit group" "value" .group) -}}
{{- printf "commit\t%s\t%s\t%s\t%s\t-\n" .repo .ref .key .group -}}
{{- end -}}
TEMPLATE
  )" || die "failed to render resource catalog"

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    fields=()
    IFS=$'\t' read -r -a fields <<<"$line"
    ((${#fields[@]} == 6)) || die "invalid resource catalog record: expected 6 tab-separated fields"
    type="${fields[0]}"
    repo="${fields[1]}"
    ref="${fields[2]}"
    key="${fields[3]}"
    group="${fields[4]}"
    label="${fields[5]}"
    [[ "$repo" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] || die "invalid repository in resource catalog: $repo"
    [[ "$key" =~ ^[[:alnum:]_-]+$ ]] || die "invalid lookup key in resource catalog: $key"
    [[ "$label" != *$'\r'* ]] || die "carriage returns are not allowed in resource labels"

    case "$type" in
    release)
      [[ "$ref" == "-" ]] || die "release resource $key must not have a commit ref"
      [[ -z "${VERSION_KEYS[$key]+x}" ]] || die "duplicate release key in resource catalog: $key"
      [[ -z "${SEEN_RESOURCE_REPOS[release:$repo]+x}" ]] || die "duplicate release repository in resource catalog: $repo"
      case "$group" in
      shell|default|extra|arkade) ;;
      *) die "invalid release group in resource catalog: $group" ;;
      esac
      VERSION_KEYS["$key"]=1
      SEEN_RESOURCE_REPOS["release:$repo"]=1
      VERSION_SPECS+=("$repo $ref $key")
      RESOURCE_GROUPS["release:$key"]="$group"
      RESOURCE_LABELS["release:$key"]="$label"
      ;;
    commit)
      [[ "$ref" =~ ^[[:alnum:]_./-]+$ && "$ref" != "-" ]] || die "invalid commit ref for resource $key: $ref"
      [[ -z "${COMMIT_KEYS[$key]+x}" ]] || die "duplicate commit key in resource catalog: $key"
      [[ -z "${SEEN_RESOURCE_REPOS[commit:$repo]+x}" ]] || die "duplicate commit repository in resource catalog: $repo"
      case "$group" in
      shell|agent-skills) ;;
      *) die "invalid commit group in resource catalog: $group" ;;
      esac
      [[ "$label" == "-" ]] || die "commit resource $key must not have a README display label"
      COMMIT_KEYS["$key"]=1
      SEEN_RESOURCE_REPOS["commit:$repo"]=1
      COMMIT_SPECS+=("$repo $ref $key")
      RESOURCE_GROUPS["commit:$key"]="$group"
      RESOURCE_LABELS["commit:$key"]="$label"
      ;;
    *)
      die "unknown resource type in catalog: $type"
      ;;
    esac
  done <<<"$catalog"

  ((${#VERSION_SPECS[@]} > 0)) || die "resource catalog has no versioned repositories"
  ((${#COMMIT_SPECS[@]} > 0)) || die "resource catalog has no commit-pinned repositories"
}

readme_section() {
  local heading="$1"

  awk -v heading="$heading" '
    $0 == heading { inside = 1; next }
    /^### / && inside { exit }
    inside { print }
  ' "$README_FILE"
}

readme_section_labels() {
  local section="$1" line
  local link_pattern='^- \[(.*)\]\([^)]*\)'

  while IFS= read -r line; do
    [[ "$line" == "- ["* ]] || continue
    [[ "$line" =~ $link_pattern ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
  done <<<"$section"
}

validate_resource_catalog() {
  local key group label section ref kind label_key labels bullet_count
  local -a template_refs=()
  local -a readme_labels=()
  local -A catalog_labels=()
  local -A readme_labels_seen=()
  local default_section extra_section arkade_section

  [[ -f "$EXTERNALS_TEMPLATE" ]] || die "missing external template: $EXTERNALS_TEMPLATE"
  [[ -f "$README_FILE" ]] || die "missing README: $README_FILE"

  default_section="$(readme_section '### Installed by default')"
  extra_section="$(readme_section '### Extra binaries')"
  arkade_section="$(readme_section '### Binaries installed via arkade')"

  for key in "${!VERSION_KEYS[@]}"; do
    group="${RESOURCE_GROUPS[release:$key]}"
    label="${RESOURCE_LABELS[release:$key]}"
    case "$group" in
    shell)
      [[ "$label" == "-" ]] || die "shell resource $key must not have a README display label"
      ;;
    default|extra|arkade)
      [[ "$label" != "-" ]] || die "binary resource $key is missing its README display label"
      label_key="$group:$label"
      [[ -z "${catalog_labels[$label_key]+x}" ]] || die "duplicate binary label in resource catalog: $label"
      catalog_labels["$label_key"]="$key"
      ;;
    esac
  done

  for group in default extra arkade; do
    case "$group" in
    default) section="$default_section" ;;
    extra) section="$extra_section" ;;
    arkade) section="$arkade_section" ;;
    esac
    if ! labels="$(readme_section_labels "$section")"; then
      die "invalid binary link in the README $group section"
    fi
    readme_labels=()
    if [[ -n "$labels" ]]; then
      mapfile -t readme_labels <<<"$labels"
    fi
    bullet_count="$(grep -cE '^- ' <<<"$section" || true)"
    ((${#readme_labels[@]} == bullet_count)) || die "README $group section contains a non-link binary entry"
    for label in "${readme_labels[@]}"; do
      label_key="$group:$label"
      [[ -n "${catalog_labels[$label_key]+x}" ]] || die "README label '$label' in $group has no matching resource"
      [[ -z "${readme_labels_seen[$label_key]+x}" ]] || die "duplicate README label '$label' in $group"
      readme_labels_seen["$label_key"]=1
    done
  done

  for label_key in "${!catalog_labels[@]}"; do
    [[ -n "${readme_labels_seen[$label_key]+x}" ]] || die "resource label '${label_key#*:}' is missing from its README group"
  done

  mapfile -t template_refs < <(grep -oE '\.(versions|commits)\.[[:alnum:]_-]+' "$EXTERNALS_TEMPLATE" | sort -u)
  ((${#template_refs[@]} > 0)) || die "no version or commit references found in $EXTERNALS_TEMPLATE"
  for ref in "${template_refs[@]}"; do
    ref="${ref#.}"
    kind="${ref%%.*}"
    key="${ref#*.}"
    case "$kind" in
    versions)
      [[ -n "${VERSION_KEYS[$key]+x}" ]] || die "external template references missing version resource: $key"
      ;;
    commits)
      [[ -n "${COMMIT_KEYS[$key]+x}" ]] || die "external template references missing commit resource: $key"
      ;;
    esac
  done
}

new_work_dir() {
  TMP_DIR="$(mktemp -d "$ROOT_DIR/$1.XXXXXX")"
  WORK_DIRS+=("$TMP_DIR")
}

cleanup_work_dirs() {
  local dir
  if ((COMMIT_IN_PROGRESS)); then
    rollback_staged_outputs
  fi
  for dir in "${WORK_DIRS[@]}"; do
    rm -rf "$dir"
  done
}
trap cleanup_work_dirs EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

spawn() {
  "$@" &
  RUNNING=$((RUNNING + 1))
  while ((RUNNING >= MAX_JOBS)); do
    if wait -n; then
      RUNNING=$((RUNNING - 1))
    else
      status=$?
      if ((status > 128)); then
        die "interrupted by signal $((status - 128))"
      fi
      RUNNING=$((RUNNING - 1))
      SPAWN_FAILURES=$((SPAWN_FAILURES + 1))
    fi
  done
}

drain() {
  local status
  local failures=$SPAWN_FAILURES
  SPAWN_FAILURES=0
  while ((RUNNING > 0)); do
    if wait -n; then
      RUNNING=$((RUNNING - 1))
    else
      status=$?
      if ((status > 128)); then
        die "interrupted by signal $((status - 128))"
      fi
      RUNNING=$((RUNNING - 1))
      failures=$((failures + 1))
    fi
  done
  ((failures == 0))
}

load_existing_versions() {
  local key line value
  local section=""

  [[ -f "$VERSIONS_FILE" ]] || return

  # The files are generated by this script, so a lightweight parser is enough
  # and avoids adding a YAML dependency just to read simple top-level maps.
  while IFS= read -r line; do
    case "$line" in
    "versions:")
      section="versions"
      ;;
    "commits:")
      section="commits"
      ;;
    "  "*": "*)
      key="${line%%:*}"
      key="${key#"${key%%[![:space:]]*}"}"
      value="${line#*: }"
      case "$section" in
      versions)
        NEW_VERSIONS["$key"]="$value"
        ;;
      commits)
        NEW_COMMITS["$key"]="$value"
        ;;
      esac
      ;;
    esac
  done <"$VERSIONS_FILE"
}

load_existing_checksums() {
  local key line value

  [[ -f "$CHECKSUMS_FILE" ]] || return

  while IFS= read -r line; do
    [[ "$line" == '  "'*'": "'*'"' ]] || continue
    key="${line#  \"}"
    key="${key%%\": \"*}"
    value="${line##*\": \"}"
    value="${value%\"}"
    CHECKSUM_CACHE["$key"]="$value"
  done <"$CHECKSUMS_FILE"
}

latest_version_for() {
  local repo="$1"
  local version
  version="$(
    { gh release view --repo "$repo" --json tagName --jq '.tagName' 2>/dev/null \
      || gh api --jq '.[0].name // empty' "repos/$repo/tags" 2>/dev/null; } \
      | sed -nE 's/^[^0-9]*([0-9]+([.][0-9]+)*)$/\1/p'
  )" || version=""
  [[ "$version" =~ ^[0-9]+([.][0-9]+)*$ ]] || version=""
  echo "$version"
}

latest_commit_for() {
  local repo="$1"
  local ref="$2"

  gh api \
    --method GET \
    --header 'Accept: application/vnd.github+json' \
    --jq '.sha' \
    "https://api.github.com/repos/$repo/commits/$ref"
}

canonical_key_for_url() {
  local url="$1"

  url="${url#https://}"
  url="${url#cdn.gh-proxy.org/https://}"
  echo "$url"
}

report_change() {
  local label="$1" new_val="$2" old_val="$3"

  if [[ -n "$old_val" && "$old_val" == "$new_val" ]]; then
    echo "$label unchanged ($new_val)"
  else
    echo "$label updated (${old_val:-none} -> $new_val)"
  fi
}

fetch_version_job() {
  local out_file="$1" repo="$2" version

  version="$(latest_version_for "$repo")"
  printf '%s' "$version" >"$out_file"
}

fetch_commit_job() {
  local out_file="$1" repo="$2" ref="$3" commit

  commit="$(latest_commit_for "$repo" "$ref" 2>/dev/null)"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || commit=""
  printf '%s' "$commit" >"$out_file"
}

# resolve_all <job_fn> <map_name> <label> <prefix_msg> <spec>...
# Each spec is "<repo> <ref> <key>"; ref is ignored by version jobs.
resolve_all() {
  local job_fn="$1" map_name="$2" label="$3" prefix_msg="$4"
  shift 4
  # shellcheck disable=SC2178
  local -n dest_map="$map_name"
  local tmp_dir idx=0 repo ref key item failures=0
  local -a results=()

  new_work_dir ".update-version-resolve"
  tmp_dir="$TMP_DIR"
  for item in "$@"; do
    read -r repo ref _ <<<"$item"
    spawn "$job_fn" "$tmp_dir/$idx" "$repo" "$ref"
    ((idx++))
  done
  drain || true

  idx=0
  for item in "$@"; do
    results+=("$(cat "$tmp_dir/$idx" 2>/dev/null)")
    ((idx++))
  done

  idx=0
  for item in "$@"; do
    read -r repo _ key <<<"$item"
    printf '%s%s ... ' "$prefix_msg" "$repo"
    if [[ -z "${results[$idx]}" ]]; then
      echo "failed"
      failures=$((failures + 1))
    else
      report_change "$label" "${results[$idx]}" "${dest_map[$key]:-}"
      dest_map["$key"]="${results[$idx]}"
    fi
    ((idx++))
  done
  ((failures == 0)) || die "failed to resolve $label for $failures repo(s)"
}

resolve_versions() {
  if ((SKIP_VERSIONS)); then
    ((${#NEW_VERSIONS[@]} > 0)) || die "no existing versions.yaml to reuse, run without -s first"
    return
  fi

  resolve_all fetch_version_job NEW_VERSIONS version "processing repo: " "${VERSION_SPECS[@]}"
  resolve_all fetch_commit_job NEW_COMMITS commit "processing repo commit: " "${COMMIT_SPECS[@]}"
}

build_versions_body() {
  local repo key spec

  echo "versions:"
  for spec in "${VERSION_SPECS[@]}"; do
    read -r repo _ key <<<"$spec"
    echo "  # https://github.com/$repo"
    echo "  $key: ${NEW_VERSIONS[$key]}"
  done

  echo
  echo "commits:"

  for spec in "${COMMIT_SPECS[@]}"; do
    read -r repo _ key <<<"$spec"
    echo "  # https://github.com/$repo"
    echo "  $key: ${NEW_COMMITS[$key]}"
  done
}

build_checksums_body() {
  local key

  echo "checksums:"
  while IFS= read -r key; do
    printf '  "%s": "%s"\n' "$key" "${NEW_CHECKSUMS[$key]}"
  done < <(printf '%s\n' "${!NEW_CHECKSUMS[@]}" | sort)
}

stage_output_file() {
  local label="$1" output_file="$2" body="$3" staged_file

  if [[ -f "$output_file" && "$body" == "$(tail -n +4 "$output_file")" ]]; then
    echo "$label unchanged, skipping write: $output_file" >&2
    return
  fi

  staged_file="$STAGING_DIR/$(basename "$output_file")"
  {
    echo "# Auto-generated by ./update-version.sh — DO NOT EDIT"
    echo "# Generated at: $(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    echo
    printf '%s\n' "$body"
  } >"$staged_file" || die "failed to stage $output_file"
  chmod 0644 "$staged_file" || die "failed to set permissions on staged $output_file"
  STAGED_OUTPUTS["$output_file"]="$staged_file"
}

validate_generated_data() {
  local spec repo ref key url

  for spec in "${VERSION_SPECS[@]}"; do
    read -r repo ref key <<<"$spec"
    [[ -n "${NEW_VERSIONS[$key]:-}" ]] || die "missing generated version for $key"
  done
  for spec in "${COMMIT_SPECS[@]}"; do
    read -r repo ref key <<<"$spec"
    [[ -n "${NEW_COMMITS[$key]:-}" ]] || die "missing generated commit for $key"
  done
  for url in "${URLS[@]}"; do
    key="$(canonical_key_for_url "$url")"
    [[ -n "${NEW_CHECKSUMS[$key]:-}" ]] || die "missing generated checksum for $url"
  done
}

rollback_staged_outputs() {
  local output_file

  for output_file in "$VERSIONS_FILE" "$CHECKSUMS_FILE"; do
    [[ -n "${STAGED_OUTPUTS[$output_file]:-}" ]] || continue
    if [[ "${OUTPUT_EXISTED[$output_file]:-0}" == 1 ]]; then
      if ! mv -f "${OUTPUT_BACKUPS[$output_file]}" "$output_file"; then
        echo "error: failed to restore original generated file: $output_file" >&2
      fi
    elif ! rm -f "$output_file"; then
      echo "error: failed to remove partially generated file: $output_file" >&2
    fi
  done
  COMMIT_IN_PROGRESS=0
}

commit_staged_outputs() {
  local output_file staged_file backup_file
  local -a output_files=()

  for output_file in "$VERSIONS_FILE" "$CHECKSUMS_FILE"; do
    staged_file="${STAGED_OUTPUTS[$output_file]:-}"
    [[ -n "$staged_file" ]] || continue
    backup_file="$STAGING_DIR/$(basename "$output_file").original"
    if [[ -e "$output_file" ]]; then
      cp -p "$output_file" "$backup_file" || die "failed to back up $output_file"
      OUTPUT_EXISTED["$output_file"]=1
      OUTPUT_BACKUPS["$output_file"]="$backup_file"
    else
      OUTPUT_EXISTED["$output_file"]=0
    fi
    output_files+=("$output_file")
  done

  ((${#output_files[@]} > 0)) || return 0
  COMMIT_IN_PROGRESS=1
  for output_file in "${output_files[@]}"; do
    staged_file="${STAGED_OUTPUTS[$output_file]}"
    if ! mv -f "$staged_file" "$output_file"; then
      rollback_staged_outputs
      die "failed to replace $output_file; original generated files restored"
    fi
  done
  COMMIT_IN_PROGRESS=0
}

stage_outputs() {
  [[ -d "$DATA_DIR" ]] || die "missing data directory: $DATA_DIR"
  STAGING_DIR="$(mktemp -d "$DATA_DIR/.update-version-stage.XXXXXX")" || die "failed to create output staging directory"
  WORK_DIRS+=("$STAGING_DIR")

  if ((!SKIP_VERSIONS)); then
    stage_output_file versions "$VERSIONS_FILE" "$(build_versions_body)"
  fi
  stage_output_file checksums "$CHECKSUMS_FILE" "$(build_checksums_body)"
  commit_staged_outputs
}

write_json_object() {
  # shellcheck disable=SC2178
  local map_name="$1" key sep=""
  # shellcheck disable=SC2178
  local -n map_ref="$map_name"
  local -a keys=()

  printf '{'
  if ((${#map_ref[@]} > 0)); then
    mapfile -t keys < <(printf '%s\n' "${!map_ref[@]}" | sort)
    for key in "${keys[@]}"; do
      printf '%s"%s":"%s"' "$sep" "$key" "${map_ref[$key]}"
      sep=","
    done
  fi
  printf '}'
}

render_override_data() {
  local os="$1" arch="$2"

  printf '{"chezmoi":{"os":"%s","arch":"%s"},"versions":' "$os" "$arch"
  write_json_object NEW_VERSIONS
  printf ',"commits":'
  write_json_object NEW_COMMITS
  printf ',"checksums":'
  write_json_object CHECKSUM_CACHE
  printf '}'
}

extract_urls() {
  sed -n -e 's/^[[:space:]]*url:[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' \
         -e 's/^[[:space:]]*-[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' \
    | grep -F '://' \
    | sort -u
}

render_target_urls() {
  local target="$1" out_file="$2"
  local os arch data config skill_suit rc=0

  os="${target%/*}"
  arch="${target#*/}"
  data="$(render_override_data "$os" "$arch")"

  config="$(env DOTFILES_EXTRA_BINS=1 DOTFILES_ARKADE_BINS=1 DOTFILES_MIRROR= \
    chezmoi --source "$ROOT_DIR" execute-template \
    --override-data "$data" \
    --file "$CONFIG_TEMPLATE")"

  # Include URLs for every selectable agent skill suite.
  for skill_suit in basic matt superpowers; do
    env DOTFILES_EXTRA_BINS=1 DOTFILES_ARKADE_BINS=1 DOTFILES_MIRROR= \
      "DOTFILES_AGENT_SKILL_SUIT=$skill_suit" \
      chezmoi --source "$ROOT_DIR" \
      --config <(printf '%s\n' "$config") \
      --config-format yaml \
      execute-template \
      --override-data "$data" \
      --file "$EXTERNALS_TEMPLATE" \
      | extract_urls >>"$out_file" || rc=1
  done
  return "$rc"
}

collect_urls() {
  local tmp_dir target

  new_work_dir .update-version-render
  local tmp_dir="$TMP_DIR"
  for target in "${targets[@]}"; do
    spawn render_target_urls "$target" "$tmp_dir/${target//\//-}"
  done
  drain || die "failed to render download URLs"

  mapfile -t URLS < <(cat "$tmp_dir"/* 2>/dev/null | sort -u)
}

checksum_job() {
  local out_file="$1" key="$2" url="$3" sha256

  if [[ -n "${CHECKSUM_CACHE[$key]:-}" ]]; then
    echo "cached checksum: $url" >&2
    printf '%s|%s\n' "$key" "${CHECKSUM_CACHE[$key]}" >"$out_file"
    return
  fi

  echo "checksumming: $url" >&2
  if sha256="$(curl --fail --silent --show-error --location --retry 3 "$url" | sha256sum | awk '{print $1}')" && [[ -n "$sha256" ]]; then
    printf '%s|%s\n' "$key" "$sha256" >"$out_file"
  else
    echo "error: failed to checksum URL: $url" >&2
    printf '%s|FAIL\n' "$key" >"$out_file"
  fi
}

update_checksums() {
  local tmp_dir idx=0 key url sha256 failures=0
  local -A seen=()

  ((${#URLS[@]} > 0)) || die "no download URLs rendered"

  new_work_dir .update-version-checksums
  local tmp_dir="$TMP_DIR"
  for url in "${URLS[@]}"; do
    key="$(canonical_key_for_url "$url")"
    [[ -n "${seen[$key]+x}" ]] && continue
    seen["$key"]=1
    spawn checksum_job "$tmp_dir/$idx" "$key" "$url"
    ((idx++))
  done
  drain || true

  while IFS='|' read -r key sha256; do
    if [[ "$sha256" == "FAIL" ]]; then
      failures=$((failures + 1))
      continue
    fi
    NEW_CHECKSUMS["$key"]="$sha256"
  done < <(cat "$tmp_dir"/* 2>/dev/null)

  ((failures == 0)) || die "$failures URL(s) failed to checksum"
  ((${#NEW_CHECKSUMS[@]} == ${#seen[@]})) || die "missing checksums for some URLs"
}

main() {
  require_command chezmoi
  require_command curl
  require_command gh
  require_command sha256sum

  load_resource_catalog
  validate_resource_catalog
  load_existing_versions
  resolve_versions
  load_existing_checksums
  collect_urls
  update_checksums
  validate_generated_data
  stage_outputs
}

main
