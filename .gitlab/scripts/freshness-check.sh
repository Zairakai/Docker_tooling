#!/usr/bin/env bash
set -euo pipefail

# Freshness check of a published image against its upstream base image and
# against the versions pinned in its Dockerfile.
#
# Level 1 (always): ntfy alert, once per new upstream version.
# Level 2 (always): one GitLab issue per new upstream version, never duplicated.
# Level 3 (AUTO_REBUILD=true only): a signed tag on main, which starts the
#   normal tag pipeline (build, scan, promote). The tag is the upstream version
#   (8.4.28), or that version with a revision (8.4.28-1) when it is already tagged.
# The open issues of the check are closed, with a note, once the image is up to date.
#
# The pins of the Dockerfile are followed in the same run: PECL extensions
# (`pecl install name-${ARG}`), GitHub releases (a release URL built from
# `${ARG}`) and apk packages (`name=version-rN`). A newer pin opens an issue, an
# ntfy alert and, with AUTO_REBUILD=true, a merge request to main that merges
# by itself once its pipeline passes. The next run tags the release (the base
# version with a revision: 8.4.28-1) because the Dockerfile has a bump on main
# that no tag contains yet.
#
# A new upstream version waits COOLDOWN_DAYS before it is used, so a release
# that is too fresh cannot break the images. A fixable CRITICAL or HIGH finding
# on the published image skips the wait.
#
# Required environment:
#   UPSTREAM_IMAGE  base image to follow, or empty to read it from the Dockerfile
#   VERSION_ENV     env variable that holds the version (PHP_VERSION, NODE_VERSION)
#   PUBLISHED_IMAGE image to compare (zairakai/php:latest)
#   AUDIT_JSON      trivy report of the published image
#   IMAGE_LABEL     short name used in titles (php, node)
# Optional: COOLDOWN_DAYS (3), AUTO_REBUILD (false), NTFY_URL, ISSUE_ASSIGNEE_ID.
# Token: FRESHNESS_TOKEN (fine-grained, issues, tags, pipelines), else GITLAB_TOKEN.

# --- Pure helpers (unit tested) ------------------------------------------------

# True when version $1 is strictly greater than version $2.
version_gt() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# Tag for version $1, given the existing tags on stdin: the version itself,
# or the version with the next revision (8.4.27, then 8.4.27-1, then 8.4.27-2).
next_release_tag() {
  local version="$1" max=-1 tag rev
  while read -r tag; do
    if [[ "${tag}" == "${version}" ]]; then
      ((max < 0)) && max=0
    elif [[ "${tag}" == "${version}"-* && "${tag#"${version}"-}" =~ ^[0-9]+$ ]]; then
      rev="${tag#"${version}"-}"
      ((rev > max)) && max=${rev}
    fi
  done
  if ((max < 0)); then
    echo "${version}"
  else
    echo "${version}-$((max + 1))"
  fi
}

# ISO 8601 date to epoch seconds (fractional seconds and +hh:mm offsets are accepted).
iso_to_epoch() {
  jq -rn --arg d "$1" '
    $d | sub("\\.[0-9]+"; "")
    | if test("[+-][0-9]{2}:[0-9]{2}$") then
      capture("^(?<t>.*)(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})$")
      | ((.t + "Z") | fromdateiso8601)
              - (if .s == "+" then 1 else -1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60)
          else fromdateiso8601 end'
}

# Whole days between an ISO date and now (or the epoch given as $2).
age_days() {
  local created now
  created=$(iso_to_epoch "$1")
  now="${2:-$(date -u +%s)}"
  echo $(((now - created) / 86400))
}

# Base image of the first FROM line, with ARG defaults resolved.
upstream_from_dockerfile() {
  local file="$1" from name value
  from=$(grep -m1 -E '^FROM ' "${file}" | awk '{print $2}')
  while [[ "${from}" =~ \$\{([A-Za-z_]+)\} ]]; do
    name="${BASH_REMATCH[1]}"
    value=$(grep -m1 -E "^ARG ${name}=" "${file}" | cut -d= -f2-)
    from="${from//\$\{${name}\}/${value}}"
  done
  echo "${from}"
}

# Number of CRITICAL or HIGH findings that have a fixed version.
fixable_count() {
  jq '[.Results[]?.Vulnerabilities[]?
         | select((.Severity == "CRITICAL" or .Severity == "HIGH") and ((.FixedVersion // "") != ""))]
         | length' "$1"
}

# Pinned versions of a Dockerfile, one per line: "type name version arg".
# The arg is the ARG that holds the version, "-" for an apk package.
pins_from_dockerfile() {
  local file="$1" name arg value
  while read -r name arg; do
    [[ -n "${name}" ]] || continue
    value=$(grep -m1 -E "^ARG ${arg}=" "${file}" | cut -d= -f2-)
    echo "pecl ${name} ${value} ${arg}"
  done < <(grep -oE 'pecl install [a-z0-9_]+-\$\{[A-Z_]+\}' "${file}" \
    | sed -E 's/pecl install ([a-z0-9_]+)-\$\{([A-Z_]+)\}/\1 \2/' | sort -u)
  while read -r name arg; do
    [[ -n "${name}" ]] || continue
    value=$(grep -m1 -E "^ARG ${arg}=" "${file}" | cut -d= -f2-)
    echo "github ${name} ${value} ${arg}"
  done < <(grep -oE 'github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/download/v?\$\{[A-Z_]+\}' "${file}" \
    | sed -E 's|github\.com/([^/]+/[^/]+)/releases/download/v?\$\{([A-Z_]+)\}|\1 \2|' | sort -u)
  grep -oE '[a-z0-9][a-z0-9+._-]*=[0-9][A-Za-z0-9+._~]*-r[0-9]+' "${file}" \
    | sort -u | while IFS='=' read -r name value; do
    echo "apk ${name} ${value} -"
  done || true
}

# Version of an apk package in an APKINDEX read on stdin (the highest one).
apkindex_version() {
  awk -v pkg="$1" 'BEGIN { RS = ""; FS = "\n" }
    {
      name = ""; version = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^P:/) name = substr($i, 3)
        if ($i ~ /^V:/) version = substr($i, 3)
      }
      if (name == pkg) print version
    }' | sort -V | tail -n1
}

# Replace a pin in a Dockerfile: type name new-version arg (see pins_from_dockerfile).
apply_pin() {
  local file="$1" type="$2" name="$3" new="$4" arg="${5:--}" escaped
  case "${type}" in
    pecl | github)
      sed -i -E "s|^(ARG ${arg}=).*|\1${new}|" "${file}"
      ;;
    apk)
      escaped=$(printf '%s' "${name}" | sed 's/[.+]/\\&/g')
      sed -i -E "s#(^|[^a-z0-9+._-])(${escaped})=[0-9][A-Za-z0-9+._~]*-r[0-9]+#\1\2=${new}#g" "${file}"
      ;;
  esac
}

# Subject of the unreleased bump: the commits of main that changed the
# Dockerfile since the last tag are read as "id subject" lines on stdin, and
# the id of the commit of the tag is $1. True when the newest one is a bump.
is_bump_unreleased() {
  local tag_commit="$1" id subject
  read -r id subject || return 1
  [[ -n "${id}" && "${id}" != "${tag_commit}" ]] || return 1
  [[ "${subject}" == "chore(deps): bump"* \
    || "${subject}" == "Merge branch 'chore/bump-pins"* ]]
}

# --- Actions (need the network, not unit tested) -------------------------------

image_env() {
  local config="$1" key="$2"
  jq -r --arg k "${key}" '.config.Env[] | select(startswith($k + "=")) | split("=")[1]' <<<"${config}"
}

# The dedicated fine-grained token, or the group token as a fallback.
gl() {
  curl -fsS --header "PRIVATE-TOKEN: ${FRESHNESS_TOKEN:-${GITLAB_TOKEN:-}}" "$@"
}

notify() {
  [[ -n "${NTFY_URL:-}" ]] || return 0
  curl -fsS -m 15 -H "Title: $1" -d "$2" "${NTFY_URL}" >/dev/null || true
}

# True when the last push pipeline of main passed.
main_is_green() {
  local status
  status=$(gl "${API}/pipelines?ref=main&source=push&per_page=1&order_by=id&sort=desc" | jq -r '.[0].status // "none"')
  [[ "${status}" == "success" ]]
}

# True when a release tag was created in the last 24 hours.
recent_tag_exists() {
  local created
  created=$(gl "${API}/repository/tags?per_page=1&order_by=updated&sort=desc" | jq -r '.[0].commit.created_at // empty')
  [[ -n "${created}" ]] && (($(age_days "${created}") < 1))
}

# Open issue with this exact title already exists.
issue_exists() {
  gl --get --data-urlencode "search=$1" --data "state=opened&in=title" "${API}/issues" \
    | jq -e --arg t "$1" 'any(.[]; .title == $t)' >/dev/null
}

create_issue() {
  local title="$1" description="$2" labels="$3"
  gl --request POST "${API}/issues" \
    --data-urlencode "title=${title}" \
    --data-urlencode "description=${description}" \
    --data-urlencode "labels=${labels}" \
    --data "assignee_ids=${ISSUE_ASSIGNEE_ID:-1367462}" | jq -r '.web_url'
}

# Close the open issues of this check: the published image is up to date, nothing is left to do.
# A refusal of the token never stops the check.
close_resolved() {
  local prefix="${1:-Rebuild ${IMAGE_LABEL} image: }" iid
  while read -r iid; do
    [[ -n "${iid}" ]] || continue
    gl --request POST --data-urlencode "body=The freshness check (${CI_PIPELINE_URL}) finds the ${IMAGE_LABEL} image up to date: nothing is left to rebuild." \
      "${API}/issues/${iid}/notes" >/dev/null || true
    if gl --request PUT --data "state_event=close" "${API}/issues/${iid}" >/dev/null; then
      echo "Issue closed: #${iid}"
    else
      echo "Issue #${iid} could not be closed (token refused?)."
    fi
  done < <(gl --get --data-urlencode "search=${prefix}" --data "state=opened&in=title&labels=Automated&per_page=100" "${API}/issues" \
    | jq -r --arg p "${prefix}" '.[] | select(.title | startswith($p)) | .iid' || true)
}

# Signed tag on the current commit, pushed with the token. Git over HTTP wants
# Basic authentication: a PRIVATE-TOKEN header is not accepted there.
setup_signing() {
  local key
  printf '%s' "${GPG_PRIVATE_KEY_B64}" | base64 -d | gpg --batch --quiet --import
  key=$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr/ {print $10; exit}')
  git config user.name "${RELEASE_SIGNER_NAME}"
  git config user.email "${RELEASE_SIGNER_EMAIL}"
  git config user.signingkey "${key}"
  git config gpg.program gpg
}

# Git over HTTP wants Basic authentication, not a PRIVATE-TOKEN header.
git_push() {
  local auth
  auth=$(printf 'oauth2:%s' "${FRESHNESS_TOKEN:-${GITLAB_TOKEN:-}}" | base64 | tr -d '\n')
  git -c "http.extraHeader=Authorization: Basic ${auth}" \
    push "${CI_SERVER_URL}/${CI_PROJECT_PATH}.git" "$@"
}

push_signed_tag() {
  local tag="$1" message="$2"
  setup_signing
  # The runner reuses its clone: drop a local tag left by an earlier failed run.
  # The remote was checked by the caller, so this tag does not exist there.
  git tag -d "${tag}" >/dev/null 2>&1 || true
  git tag -s "${tag}" -m "${message}"
  git_push "refs/tags/${tag}"
}

# Latest stable version of a pin: type name.
latest_pin() {
  case "$1" in
    pecl)
      curl -fsS -m 15 "https://pecl.php.net/rest/r/${2}/stable.txt"
      ;;
    github)
      curl -fsS -m 15 "https://api.github.com/repos/${2}/releases/latest" \
        | jq -r '.tag_name | ltrimstr("v")'
      ;;
    apk)
      apkindex_version "$2" <"${APKINDEX_FILE}"
      ;;
  esac
}

# The APKINDEX of the Alpine release of an image, main and community: the
# apk packages are looked up there. Image in $1, output file in $2.
fetch_apkindex() {
  local release repo
  release=$(crane export "$1" - 2>/dev/null \
    | tar -xOf - etc/alpine-release 2>/dev/null | cut -d. -f1,2 || true)
  [[ -n "${release}" ]] || return 1
  : >"$2"
  for repo in main community; do
    curl -fsS -m 120 \
      "https://dl-cdn.alpinelinux.org/alpine/v${release}/${repo}/x86_64/APKINDEX.tar.gz" \
      | tar -xzO APKINDEX >>"$2"
    echo >>"$2"
  done
}

# The pins of a Dockerfile that have a newer release, as "type name current
# latest arg" lines.
pin_updates() {
  local file="$1" type name current arg latest
  while read -r type name current arg; do
    [[ -n "${current}" ]] || continue
    latest=$(latest_pin "${type}" "${name}") || latest=""
    if [[ -z "${latest}" ]]; then
      echo "No release found for ${type} ${name}." >&2
      continue
    fi
    if version_gt "${latest}" "${current}"; then
      echo "${type} ${name} ${current} ${latest} ${arg}"
    fi
  done < <(pins_from_dockerfile "${file}")
}

# True when the commits of main that changed the Dockerfile since the last tag
# start with a bump of the pins.
bump_unreleased() {
  local created tag_commit
  read -r created tag_commit < <(
    gl "${API}/repository/tags?per_page=1&order_by=updated&sort=desc" \
      | jq -r '.[0] | "\(.commit.created_at) \(.commit.id)"'
  )
  [[ -n "${created}" && "${created}" != "null" ]] || return 1
  gl --get --data-urlencode "since=${created}" \
    --data "ref_name=main&path=Dockerfile&per_page=1" \
    "${API}/repository/commits" \
    | jq -r '.[0] | select(.) | "\(.id) \(.title)"' \
    | is_bump_unreleased "${tag_commit}"
}

# An open merge request of a bump already exists.
bump_mr_open() {
  gl --get --data-urlencode "search=chore(deps): bump" \
    --data "state=opened&in=title" "${API}/merge_requests" \
    | jq -e 'length > 0' >/dev/null
}

# Bump the pins on a branch, open a merge request to main and let it merge by
# itself once its pipeline passes. The updates are on stdin.
open_bump_mr() {
  local branch type name current latest arg list="" iid
  branch="chore/bump-pins-$(date -u +%Y%m%d)"
  setup_signing
  git checkout -q -B "${branch}"
  while read -r type name current latest arg; do
    apply_pin Dockerfile "${type}" "${name}" "${latest}" "${arg}"
    list+="- ${name}: ${current} to ${latest}"$'\n'
  done
  git add Dockerfile
  git commit -S -q -m "chore(deps): bump the pinned versions" -m "${list}"
  git_push "${branch}"
  iid=$(gl --request POST "${API}/merge_requests" \
    --data-urlencode "source_branch=${branch}" \
    --data-urlencode "target_branch=main" \
    --data-urlencode "title=chore(deps): bump the pinned versions" \
    --data-urlencode "description=## Summary

Bumps the pinned versions of the Dockerfile to their latest release:

${list}
Opened by the freshness check (${CI_PIPELINE_URL}). It merges by itself once the pipeline passes; the next run tags the release.

## Not validated

- The pipeline of this request has not run yet." \
    --data "remove_source_branch=true&squash=false" | jq -r '.iid')

  for _ in 1 2 3 4 5 6; do
    if gl --request PUT --data "merge_when_pipeline_succeeds=true" \
      "${API}/merge_requests/${iid}/merge" >/dev/null 2>&1; then
      echo "Merge request !${iid} set to merge by itself."
      return 0
    fi
    sleep 10
  done
  echo "Merge request !${iid} could not be set to merge by itself."
}

# What to do with the newer pins: the issue, the alert, and the merge request.
handle_pin_updates() {
  local updates="$1" auto="$2" title list url
  list=$(awk '{print $2 " " $4}' <<<"${updates}" | paste -sd, | sed 's/,/, /g')
  title="Update ${IMAGE_LABEL} pins: ${list}"
  if ! issue_exists "${title}"; then
    url=$(create_issue "${title}" "Newer releases of the pinned versions:

$(awk '{print "- " $2 ": " $3 " to " $4}' <<<"${updates}")

Automatic merge request: ${auto}

Pipeline: ${CI_PIPELINE_URL}" "Kind::Chore,Area::CI/CD,Automated")
    echo "Issue created: ${url}"
    notify "${IMAGE_LABEL} image: pins to update" "${list}. ${url}"
  else
    echo "Issue already open: ${title}"
  fi
  if [[ "${auto}" != true ]]; then
    echo "AUTO_REBUILD is off: bump the pins by hand."
    return 0
  fi
  if bump_mr_open; then
    echo "A bump merge request is already open."
    return 0
  fi
  if ! main_is_green; then
    echo "Last pipeline of main is not green: no automatic bump."
    return 0
  fi
  open_bump_mr <<<"${updates}"
  notify "${IMAGE_LABEL} image: pins merge request" "${list}."
}

main() {
  : "${VERSION_ENV:?}" "${PUBLISHED_IMAGE:?}" "${AUDIT_JSON:?}" "${IMAGE_LABEL:?}"
  local cooldown="${COOLDOWN_DAYS:-3}" auto="${AUTO_REBUILD:-false}"
  local upstream="${UPSTREAM_IMAGE:-}"
  [[ -n "${upstream}" ]] || upstream=$(upstream_from_dockerfile Dockerfile)
  API="${CI_API_V4_URL}/projects/${CI_PROJECT_ID}"

  APKINDEX_FILE=$(mktemp)
  if ! fetch_apkindex "${upstream}" "${APKINDEX_FILE}"; then
    echo "No Alpine index for ${upstream}: the apk pins are not checked."
    : >"${APKINDEX_FILE}"
  fi
  local updates
  updates=$(pin_updates Dockerfile)
  [[ -z "${updates}" ]] || echo "Newer pins:"$'\n'"${updates}"

  local up_cfg pub_cfg up_ver pub_ver up_created pub_created
  up_cfg=$(crane config "${upstream}")
  pub_cfg=$(crane config "${PUBLISHED_IMAGE}")
  up_ver=$(image_env "${up_cfg}" "${VERSION_ENV}")
  pub_ver=$(image_env "${pub_cfg}" "${VERSION_ENV}")
  up_created=$(jq -r '.created' <<<"${up_cfg}")
  pub_created=$(jq -r '.created' <<<"${pub_cfg}")

  local age fixable
  age=$(age_days "${up_created}")
  fixable=$(fixable_count "${AUDIT_JSON}")

  echo "Upstream  ${upstream}: ${up_ver} (${age} day(s) old)"
  echo "Published ${PUBLISHED_IMAGE}: ${pub_ver}"
  echo "Fixable CRITICAL/HIGH findings on the published image: ${fixable}"

  # What makes a rebuild useful: a newer upstream version, or a refreshed
  # base while the published image still has fixable findings.
  local reason=""
  if version_gt "${up_ver}" "${pub_ver}"; then
    reason="new upstream version ${up_ver}"
  elif ((fixable > 0)) && [[ "$(iso_to_epoch "${up_created}")" -gt "$(iso_to_epoch "${pub_created}")" ]]; then
    reason="refreshed base image with ${fixable} fixable finding(s)"
  fi
  # A bump of the pins on main that no tag contains yet is a release to tag.
  local bump_release=false
  if [[ -z "${reason}" && -z "${updates}" ]] && bump_unreleased; then
    reason="pins bumped on main, not released yet"
    bump_release=true
  fi
  if [[ -z "${reason}" && -z "${updates}" ]]; then
    echo "Up to date, nothing to do."
    close_resolved
    close_resolved "Update ${IMAGE_LABEL} pins: "
    return 0
  fi
  if [[ -n "${updates}" ]]; then
    handle_pin_updates "${updates}" "${auto}"
  fi
  if [[ -z "${reason}" ]]; then
    return 0
  fi

  local urgent=false eligible=false
  ((fixable > 0)) && urgent=true
  if [[ "${urgent}" == true || "${bump_release}" == true ]] || ((age >= cooldown)); then
    eligible=true
  fi

  local title="Rebuild ${IMAGE_LABEL} image: ${up_ver}"
  local labels="Kind::Chore,Area::CI/CD,Automated"
  [[ "${urgent}" == true ]] && labels="Kind::Security,Area::Security,Automated"

  if ! issue_exists "${title}"; then
    local body
    body="Reason: ${reason}.

- Published: \`${PUBLISHED_IMAGE}\` (${pub_ver})
- Upstream: \`${upstream}\` (${up_ver}, ${age} day(s) old)
- Fixable CRITICAL or HIGH findings: ${fixable}
- Cooldown: ${cooldown} day(s)$([[ "${urgent}" == true ]] && echo ", skipped (fixable findings)")
- Automatic rebuild: ${auto}

Pipeline: ${CI_PIPELINE_URL}"
    local url
    url=$(create_issue "${title}" "${body}" "${labels}")
    echo "Issue created: ${url}"
    notify "${IMAGE_LABEL} image: rebuild needed" "${reason}. ${url}"
  else
    echo "Issue already open: ${title}"
  fi

  if [[ "${eligible}" != true ]]; then
    echo "Cooldown not over yet (${age}/${cooldown} days): no rebuild."
    return 0
  fi
  if [[ "${auto}" != true ]]; then
    echo "AUTO_REBUILD is off: tag the release by hand."
    return 0
  fi
  if [[ -n "${updates}" && "${urgent}" != true ]]; then
    echo "Pins are being bumped: the tag waits for the merge request."
    return 0
  fi
  if ! main_is_green; then
    echo "Last pipeline of main is not green: no automatic tag."
    return 0
  fi
  if recent_tag_exists; then
    echo "A tag was created in the last 24 hours: no automatic tag."
    return 0
  fi

  local tag
  tag=$(gl "${API}/repository/tags?per_page=100&search=${up_ver}" | jq -r '.[].name' | next_release_tag "${up_ver}")
  push_signed_tag "${tag}" "Rebuild on ${IMAGE_LABEL} ${up_ver}"
  echo "Tag ${tag} pushed."
  notify "${IMAGE_LABEL} image: tag ${tag}" "Automatic rebuild started (${reason})."
}

# Run only when executed, so the tests can source the helpers.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
