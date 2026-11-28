#!/usr/bin/env bats

bats_require_minimum_version 1.5.0
load "../helpers/common"

# freshness-check.sh - helpers of the scheduled freshness check
# ================

use_script() {
  PROJECT_ROOT="${PROJECT_ROOT:-$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)}"
  SCRIPT="${PROJECT_ROOT}/.gitlab/scripts/freshness-check.sh"
  # shellcheck source=/dev/null
  source "${SCRIPT}"
}

@test "freshness-check.sh exists and is executable" {
  use_script
  [[ -f "${SCRIPT}" ]]
  [[ -x "${SCRIPT}" ]]
}

@test "freshness-check.sh uses env shebang and strict mode" {
  use_script
  run head -1 "${SCRIPT}"
  [[ "$output" == "#!/usr/bin/env bash" ]]
  run grep -q "set -euo pipefail" "${SCRIPT}"
  [[ "$status" -eq 0 ]]
}

@test "version_gt compares patch numbers numerically" {
  use_script
  version_gt 8.4.27 8.4.9
  ! version_gt 8.4.9 8.4.27
  ! version_gt 8.4.27 8.4.27
}

@test "next_release_tag is the version itself when it is not tagged yet" {
  use_script
  run bash -c "source '${SCRIPT}'; printf '%s\n' v1.2.0 1.3.3 8.4.26 | next_release_tag 8.4.27"
  [[ "$output" == "8.4.27" ]]
}

@test "next_release_tag adds the first revision to a tagged version" {
  use_script
  run bash -c "source '${SCRIPT}'; printf '%s\n' 8.4.27 | next_release_tag 8.4.27"
  [[ "$output" == "8.4.27-1" ]]
}

@test "next_release_tag takes the next revision and ignores other tags" {
  use_script
  run bash -c "source '${SCRIPT}'; printf '%s\n' 8.4.27 8.4.27-1 8.4.27-2 8.4.270 8.4.27-rc.1 | next_release_tag 8.4.27"
  [[ "$output" == "8.4.27-3" ]]
}

@test "age_days counts whole days from an ISO date" {
  use_script
  # 2026-10-23T12:00:00Z, a literal because busybox date has no -d
  now=1792756800
  [[ "$(age_days "2026-10-20T11:00:00.123456789Z" "${now}")" == "3" ]]
  [[ "$(age_days "2026-10-22T13:00:00Z" "${now}")" == "0" ]]
}

@test "iso_to_epoch accepts a +hh:mm offset like the GitLab API returns" {
  use_script
  [[ "$(iso_to_epoch "2026-10-11T12:35:13+02:00")" == "$(iso_to_epoch "2026-10-11T10:35:13Z")" ]]
  [[ "$(iso_to_epoch "2026-10-11T08:05:00-04:30")" == "$(iso_to_epoch "2026-10-11T12:35:00Z")" ]]
}

@test "fixable_count counts CRITICAL and HIGH findings with a fix" {
  use_script
  report="${BATS_TEST_TMPDIR}/trivy.json"
  cat > "${report}" <<'JSON'
{"Results":[{"Vulnerabilities":[
  {"Severity":"CRITICAL","FixedVersion":"1.2.3"},
  {"Severity":"CRITICAL"},
  {"Severity":"HIGH","FixedVersion":"2.0"},
  {"Severity":"MEDIUM","FixedVersion":"3.0"}
]},{}]}
JSON
  [[ "$(fixable_count "${report}")" == "2" ]]
}

@test "fixable_count is 0 for a report without findings" {
  use_script
  report="${BATS_TEST_TMPDIR}/empty.json"
  echo '{"Results":[]}' > "${report}"
  [[ "$(fixable_count "${report}")" == "0" ]]
}

@test "upstream_from_dockerfile reads the base image of the Dockerfile" {
  use_script
  dockerfile="${BATS_TEST_TMPDIR}/Dockerfile"
  printf 'FROM php:8.4-fpm-alpine AS base\n' > "${dockerfile}"
  [[ "$(upstream_from_dockerfile "${dockerfile}")" == "php:8.4-fpm-alpine" ]]
}

@test "upstream_from_dockerfile resolves an ARG default" {
  use_script
  dockerfile="${BATS_TEST_TMPDIR}/Dockerfile"
  printf 'ARG NODE_VERSION=24.22\nFROM node:${NODE_VERSION}-alpine AS base\n' > "${dockerfile}"
  [[ "$(upstream_from_dockerfile "${dockerfile}")" == "node:24.22-alpine" ]]
}

@test "freshness-check.sh closes the open issues once the image is up to date" {
  use_script
  run grep -n "close_resolved" "${SCRIPT}"
  [[ "$status" -eq 0 ]]
  [[ "$(declare -F close_resolved)" == "close_resolved" ]]
}

# pins of the Dockerfile
# ================

write_pins_dockerfile() {
  cat >"${BATS_TEST_TMPDIR}/Dockerfile" <<'DOCKERFILE'
ARG REDIS_VERSION=6.3.0
ARG PHPDOCUMENTOR_VERSION=3.10.0
RUN apk add --no-cache \
  git=2.52.0-r0 \
  g++=14.2.0-r1 \
  libstdc++=14.2.0-r1 \
  && pecl install redis-${REDIS_VERSION} \
  && curl -sL "https://github.com/phpDocumentor/phpDocumentor/releases/download/v${PHPDOCUMENTOR_VERSION}/p.phar"
RUN apk add curl=8.5.0-r0
ENV FOO=1.2.3-r1x
DOCKERFILE
}

@test "pins_from_dockerfile lists the pecl, github and apk pins" {
  use_script
  write_pins_dockerfile
  run pins_from_dockerfile "${BATS_TEST_TMPDIR}/Dockerfile"
  [[ "${output}" == *"pecl redis 6.3.0 REDIS_VERSION"* ]]
  [[ "${output}" == *"github phpDocumentor/phpDocumentor 3.10.0 PHPDOCUMENTOR_VERSION"* ]]
  [[ "${output}" == *"apk git 2.52.0-r0 -"* ]]
  [[ "${output}" == *"apk g++ 14.2.0-r1 -"* ]]
  [[ "${output}" == *"apk curl 8.5.0-r0 -"* ]]
  [[ "${output}" != *"FOO"* ]]
}

@test "pins_from_dockerfile is empty for a Dockerfile without pins" {
  use_script
  printf 'FROM alpine\nRUN apk add git\n' >"${BATS_TEST_TMPDIR}/Dockerfile"
  run pins_from_dockerfile "${BATS_TEST_TMPDIR}/Dockerfile"
  [[ "${status}" -eq 0 ]]
  [[ -z "${output}" ]]
}

@test "apply_pin changes an apk pin and keeps the packages with a longer name" {
  use_script
  write_pins_dockerfile
  apply_pin "${BATS_TEST_TMPDIR}/Dockerfile" apk g++ 14.3.0-r0
  apply_pin "${BATS_TEST_TMPDIR}/Dockerfile" apk git 2.53.0-r0
  run cat "${BATS_TEST_TMPDIR}/Dockerfile"
  [[ "${output}" == *"g++=14.3.0-r0"* ]]
  [[ "${output}" == *"git=2.53.0-r0"* ]]
  [[ "${output}" == *"libstdc++=14.2.0-r1"* ]]
}

@test "apply_pin changes the ARG of a pecl or github pin" {
  use_script
  write_pins_dockerfile
  apply_pin "${BATS_TEST_TMPDIR}/Dockerfile" pecl redis 6.4.0 REDIS_VERSION
  apply_pin "${BATS_TEST_TMPDIR}/Dockerfile" github x/y 4.0.0 PHPDOCUMENTOR_VERSION
  run cat "${BATS_TEST_TMPDIR}/Dockerfile"
  [[ "${output}" == *"ARG REDIS_VERSION=6.4.0"* ]]
  [[ "${output}" == *"ARG PHPDOCUMENTOR_VERSION=4.0.0"* ]]
}

@test "apkindex_version takes the highest version of the exact package" {
  use_script
  run bash -c "source '${SCRIPT}'; printf 'P:git\nV:2.50.0-r0\n\nP:git\nV:2.52.0-r0\n\nP:gitk\nV:9.9-r0\n' | apkindex_version git"
  [[ "${output}" == "2.52.0-r0" ]]
}

@test "apkindex_version is empty for an unknown package" {
  use_script
  run bash -c "source '${SCRIPT}'; printf 'P:git\nV:2.50.0-r0\n' | apkindex_version nope"
  [[ -z "${output}" ]]
}

@test "is_bump_unreleased is true for a bump that no tag contains" {
  use_script
  run bash -c "source '${SCRIPT}'; echo 'abc chore(deps): bump the pinned versions' | is_bump_unreleased def"
  [[ "${status}" -eq 0 ]]
  run bash -c "source '${SCRIPT}'; echo \"abc Merge branch 'chore/bump-pins-20261129' into 'main'\" | is_bump_unreleased def"
  [[ "${status}" -eq 0 ]]
}

@test "is_bump_unreleased is false for the commit of the tag or another change" {
  use_script
  run bash -c "source '${SCRIPT}'; echo 'abc chore(deps): bump the pinned versions' | is_bump_unreleased abc"
  [[ "${status}" -ne 0 ]]
  run bash -c "source '${SCRIPT}'; echo 'abc feat(php): add jq' | is_bump_unreleased def"
  [[ "${status}" -ne 0 ]]
  run bash -c "source '${SCRIPT}'; printf '' | is_bump_unreleased def"
  [[ "${status}" -ne 0 ]]
}
