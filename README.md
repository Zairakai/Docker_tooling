<p align="center">
  <img src="assets/banner.png" width="720" alt="Zairakai Tooling: shared development tooling for the Zairakai Dockers" />
</p>

# Zairakai Tooling

[![Main][pipeline-main-badge]][pipeline-main-link]
[![Develop][pipeline-develop-badge]][pipeline-develop-link]

[![License][license-badge]][license]
[![Security][security-badge]][security]

Shared development tooling for the Zairakai Dockers: quality checks (ShellCheck, Hadolint, markdownlint, BATS), Git helpers, project templates and the reusable scripts of the GitLab pipelines. It is added to each Docker project as the `tools/zairakai` submodule.

---

## Features

| Tool | Responsibility |
| :--- | :--- |
| **ShellCheck** | 100% shell script compliance, zero warnings tolerated. |
| **Hadolint** | Dockerfile best practices validation. |
| **Markdownlint** | Documentation consistency. |
| **BATS** | Shell script testing framework (unit and integration). |
| **Git utilities** | Update the submodules, fast-forward the local branches, delete the merged ones. |
| **CI/CD scripts** | Release notes, security scan, freshness check against the upstream image, check of the release tag. |
| **Templates** | `.editorconfig`, `CONTRIBUTING.md`, `SECURITY.md` and `LICENSE` for a new project. |

---

## Quick start

### Add as a submodule

```bash
git submodule add https://gitlab.com/zairakai/dockers/tooling.git tools/zairakai
git submodule update --init --recursive
```

### Integrate in your project

```makefile
# Override project metadata (optional)
PROJECT_NAME := My Awesome Project
TWITCH_URL := https://twitch.tv/mychannel
GITLAB_URL := https://gitlab.com/mygroup/myproject

# Include tooling
include tools/zairakai/make/core.mk
```

### Initialize the project files

```bash
# Generate the standard files (CONTRIBUTING.md, SECURITY.md, LICENSE, .editorconfig)
bash tools/zairakai/scripts/init-project.sh
```

### Install the tools

```bash
make install-shellcheck
make install-hadolint
make install-markdownlint
make install-bats
```

---

## Usage

```bash
make help              # Show all available commands

make quality           # Run all quality checks (markdown + shell + docker)
make ci-full           # Run quality checks + tests (complete validation)

# Individual checks
make shellcheck        # Check shell scripts for errors and warnings
make hadolint          # Check Dockerfile for best practices
make markdownlint      # Check Markdown files for style issues
make markdownlint-fix  # Auto-fix Markdown style issues

# Tests
make bats              # Run all tests (unit + integration)
make bats-unit         # Run the unit tests only
make bats-integration  # Run the integration tests only

# Git utilities
make git-submodules    # Install and update the submodules
make git-update        # Fast-forward all local branches tracking a remote
make git-cleanup       # Delete the local branches whose remote branch no longer exists
```

---

## CI/CD scripts

Reusable scripts for the GitLab pipelines, called from the project through the submodule (`tools/zairakai/.gitlab/scripts/`).

<details>
<summary>Generate release notes</summary>

```bash
# Usage in .gitlab-ci.yml
bash tools/zairakai/.gitlab/scripts/generate-release-notes.sh v1.0.0 v1.1.0 > RELEASE_NOTES.md
```

- Follows Conventional Commits (feat, fix, docs, etc.)
- Extracts ticket IDs (#1234)
- Detects BREAKING CHANGES
- Lists closed issues

</details>

<details>
<summary>Security scan</summary>

```bash
# Usage in .gitlab-ci.yml
bash tools/zairakai/.gitlab/scripts/security-scan.sh zairakai/my-image v1.0.0
```

- Scans with Trivy
- Configurable severity (CRITICAL and HIGH by default)
- Fails the pipeline on vulnerabilities

</details>

<details>
<summary>Freshness check of an image</summary>

`freshness-check.sh` compares a published image with its upstream base image (PHP, Node) and works on three levels:

1. an ntfy alert, once per new upstream version;
2. one GitLab issue per new upstream version, never duplicated, closed with a note once the image is up to date;
3. with `AUTO_REBUILD=true` only, a signed tag on `main`, which starts the normal tag pipeline (build, scan, promote).

The same run follows the versions pinned in the Dockerfile: PECL extensions (`pecl install name-${ARG}`), GitHub releases (a release URL built from `${ARG}`) and apk packages (`name=version-rN`, looked up in the APKINDEX of the Alpine release of the base image). A newer pin opens an issue and an ntfy alert; with `AUTO_REBUILD=true` it also opens a signed `chore(deps): bump the pinned versions` merge request to `main`, which merges by itself once its pipeline passes. The next run tags the release, because `main` then holds a bump that no tag contains: the version of the base image with a revision (`8.4.28-1`). The pins wait for no cooldown: the pipeline of the merge request is the check.

A new upstream version waits `COOLDOWN_DAYS` (3 by default) before it is used, so a release that is too fresh cannot break the images. A fixable CRITICAL or HIGH finding on the published image skips the wait.

```bash
# Usage in a scheduled pipeline
bash tools/zairakai/.gitlab/scripts/freshness-check.sh
```

The token (`FRESHNESS_TOKEN`) needs the rights to read and write the repository (branches, tags), the merge requests, the issues and the pipelines.

Required environment: `VERSION_ENV` (`PHP_VERSION`, `NODE_VERSION`), `PUBLISHED_IMAGE`, `AUDIT_JSON` and `IMAGE_LABEL`; `UPSTREAM_IMAGE` is read from the Dockerfile when empty. Optional: `COOLDOWN_DAYS`, `AUTO_REBUILD`, `NTFY_URL`, `ISSUE_ASSIGNEE_ID`. Token: `FRESHNESS_TOKEN`, else `GITLAB_TOKEN`.

</details>

<details>
<summary>Check the tag of a release</summary>

`check-tag-version.sh` checks the tag of a base image release against its Dockerfile. The tag is the version of the base image (`24.22.2`), or that version with a revision (`24.22.2-1`) for a new build of the same upstream version. Anything else, a pre-release included, is refused.

```bash
# Usage in the tag pipeline
bash tools/zairakai/.gitlab/scripts/check-tag-version.sh
```

Required environment: `CI_COMMIT_TAG` and `VERSION_ENV`. It needs `crane` and the Dockerfile in the current directory.

</details>

---

## Project structure

<details>
<summary>Layout of the submodule</summary>

```bash
tools/zairakai/
├── .tool-versions           # Tool version specifications
│
├── .gitlab/
│   └── scripts/             # CI/CD scripts (reusable across projects)
│       ├── check-tag-version.sh
│       ├── freshness-check.sh
│       ├── generate-release-notes.sh
│       └── security-scan.sh
│
├── make/                    # Modular Makefile targets
│   ├── core.mk              # Main entry point
│   ├── variables.mk         # Shared configuration
│   ├── help.mk              # Help system
│   ├── markdownlint.mk      # Markdownlint integration
│   ├── shellcheck.mk        # ShellCheck integration
│   ├── hadolint.mk          # Hadolint integration
│   ├── quality.mk           # Quality aggregation
│   ├── bats.mk              # BATS testing integration
│   └── utils.mk             # Git utilities
│
├── scripts/                 # Development scripts (local use)
│   ├── init-project.sh      # Initialize a project with the templates
│   ├── markdownlint.sh
│   ├── shellcheck.sh
│   ├── hadolint.sh
│   ├── install-*.sh         # Idempotent installers
│   ├── git-submodules.sh
│   ├── git-update.sh
│   └── git-cleanup.sh
│
├── templates/               # Project file templates
│   ├── .editorconfig        # Editor configuration
│   ├── CONTRIBUTING.md      # Contribution guidelines
│   ├── SECURITY.md          # Security policy
│   └── LICENSE              # MIT License
│
└── tests/
    ├── helpers/
    │   └── common.bash      # Shared BATS helpers
    └── unit/                # BATS unit tests
```

</details>

---

## Tool versions

In CI, the versions of the tools are variables of the `zairakai/dockers` GitLab group (`ALPINE_IMAGE`, `SHELLCHECK_IMAGE`, `HADOLINT_IMAGE`, `BATS_IMAGE`, `KANIKO_IMAGE`, `RELEASE_CLI_IMAGE`, `CRANE_VERSION`, `TRIVY_VERSION`): no pipeline file repeats them. For a local install, the versions are read from `.toolversions`, which follows the group variables.

<details>
<summary>Local versions and override</summary>

```bash
shellcheck=0.11.0
hadolint=2.15.1
markdownlint-cli2=latest
bats=1.14.0
trivy=0.76.2
```

Override through the environment:

```bash
SHELLCHECK_VERSION=0.10.0 make install-shellcheck
```

</details>

---

## Requirements

- **Bash** 4.0+
- **Make** 3.81+
- **Git** 2.0+
- **curl** (for the binary downloads)

<details>
<summary>OS support</summary>

- Linux (apt, dnf, pacman, apk)
- macOS (Homebrew)
- Windows: use WSL2

</details>

---

## Best practices

<details>
<summary>Shell scripts, documentation and tests</summary>

### Shell scripts

- Always use `#!/usr/bin/env bash`
- Start with `set -euo pipefail`
- Indent with 2 spaces
- 100% ShellCheck compliance (zero warnings)

### Documentation

- Markdownlint compliance
- Code blocks with the language specified
- Clear examples

### Tests

- Add BATS tests for new features
- Unit tests in `tests/unit/`
- Integration tests in `tests/integration/`

</details>

---

## Development

See [CONTRIBUTING.md][contributing] for the workflow and the quality standards. `make quality` and `make bats` run the checks and the tests of this repository.

## Links

- [GitLab Repository][gitlab-repository]
- [Dockers][dockers]
- [Twitch Channel][twitch-channel]

## License

MIT License - see [LICENSE][license]

## Getting Help

[![License][license-badge]][license]
[![Security Policy][security-badge]][security]
[![Issues][issues-badge]][issues]

Made by [Zairakai][gitlab-link]

<!-- Reference Links -->

[pipeline-main-badge]: https://gitlab.com/zairakai/dockers/tooling/badges/main/pipeline.svg?ignore_skipped=true&key_text=Main
[pipeline-main-link]: https://gitlab.com/zairakai/dockers/tooling/-/commits/main
[pipeline-develop-badge]: https://gitlab.com/zairakai/dockers/tooling/badges/develop/pipeline.svg?ignore_skipped=true&key_text=Develop
[pipeline-develop-link]: https://gitlab.com/zairakai/dockers/tooling/-/commits/develop
[license-badge]: https://img.shields.io/badge/license-MIT-blue.svg
[license]: ./LICENSE
[security-badge]: https://img.shields.io/badge/security-scanned-green.svg
[security]: ./SECURITY.md
[issues-badge]: https://img.shields.io/gitlab/issues/open-raw/zairakai%2Fdockers%2Ftooling?logo=gitlab&label=Issues
[issues]: https://gitlab.com/zairakai/dockers/tooling/-/issues
[contributing]: ./CONTRIBUTING.md
[gitlab-repository]: https://gitlab.com/zairakai/dockers/tooling
[dockers]: https://gitlab.com/zairakai/dockers
[twitch-channel]: https://twitch.tv/zairakai
[gitlab-link]: https://gitlab.com/zairakai
