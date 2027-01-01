# shellcheck shell=bash

# NAME
#   common-functions.sh - Shell library for managing and building Maven projects
#
# SYNOPSIS
#   Source this file in your shell script to gain access to helper functions for handling Maven projects.
#
# DESCRIPTION
#   This file is a shell script library intended to be sourced by other scripts.
#   It provides helper functions such as `exec_mvn` to build or handle Maven-based projects.
#   The script processes multiple projects at once and generates logs for each task performed.
#
# INPUT VARIABLES
#   - dir: (Required, injected by caller) The directory path injected by the caller. This is used to determine the root directory.
#   - ONLY_MAVEN: (Optional) If set to true (default), only Maven-based projects will be processed.
#   - MAVEN_PROJECTS_DIR: (Optional) Directory containing Maven project checkouts, defaults to `maven`.
#   - PROJECTS: (Optional) Space-separated list of projects to process, defaulting to the contents of `${MAVEN_PROJECTS_DIR}/.repo/project.list`.
#   - PREVIEW_LOGLINES: (Optional) Number of log lines to preview in case of a build failure.
#   - FAIL_FAST: (Optional) If set to true, the script will exit immediately upon a build failure.
#
# OUTPUT VARIABLES
#   - root: Absolute path to the parent directory of the given `dir`.
#   - noof_projects: Count of the projects being processed.
#   - Logs are stored per project under `logs/<project>/<task>-<pid>.log`.
#
# FUNCTIONS
#   exec_mvn(project, task, counter, opts, goals)
#       Executes the Maven build for a given project.
#       - project: Path to the Maven project directory.
#       - task: A descriptive name for the task (used in logs).
#       - counter: Current project number being processed.
#       - opts: Additional options for the Maven command.
#       - goals: Space-separated list of Maven goals to execute.
#
#       The function checks for the presence of `pom.xml` to identify a Maven project
#       and determines whether to use the Maven wrapper (`mvnw`) if available.
#       Logs build results (succeeded/failed) in the appropriate log directory.
#

: "${ONLY_MAVEN:=true}"
: "${MAVEN_PROJECTS_DIR:=maven}"
: "${SETTINGS:=${PWD}/settings.xml}"

# --- Parallelism (Phase 4) -------------------------------------------------
# CPU detection (Linux/macOS) for callers that want to scale to the machine.
detect_cpu_count() {
  if command -v nproc >/dev/null 2>&1; then
    nproc
  elif [[ "$(uname)" == "Darwin" ]]; then
    sysctl -n hw.ncpu
  else
    getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4
  fi
}

# Max concurrent build jobs. Default 1 = sequential (historical behaviour, zero
# risk). Set >1 to parallelise. NOTE: concurrent builds may share a local Maven
# repo -- resolver's enhanced-LRM locking + isolated-m2-projects.txt cover the
# worst offenders; run-compat-matrix parallelises over VARIANTS (distinct repos)
# so its cells never collide.
: "${PARALLEL_JOBS:=1}"

# run_parallel <max_jobs> <worker_fn> <item> [item ...]
# Runs worker_fn for each item, at most <max_jobs> concurrently, invoking it as
#   worker_fn <item> <index>
# Portable to macOS /bin/bash 3.2 (no `wait -n`): throttles by polling the
# running-job count. Each worker should emit its console output as a single
# printf line so concurrent lines stay intact.
run_parallel() {
  local max_jobs="$1"; shift
  local worker="$1"; shift
  local item idx=0
  for item in "$@"; do
    while [ "$(jobs -rp 2>/dev/null | wc -l | tr -d ' ')" -ge "${max_jobs}" ]; do
      sleep 0.2
    done
    idx=$((idx + 1))
    "${worker}" "${item}" "${idx}" &
  done
  wait
}
# Find a Maven binary by version, searching known installation locations.
# Checks (in order): SDKman, GitHub Actions tool-cache, MAVEN_HOMES (custom).
# Returns the path to the mvn binary, or empty string if not found.
find_mvn_by_version() {
  local version="$1"
  local candidate

  # SDKman (local development)
  candidate="${HOME}/.sdkman/candidates/maven/${version}/bin/mvn"
  if [[ -x "${candidate}" ]]; then
    echo "${candidate}"
    return
  fi

  # GitHub Actions tool-cache (stCarolas/setup-maven)
  if [[ -n "${RUNNER_TOOL_CACHE:-}" ]]; then
    candidate="${RUNNER_TOOL_CACHE}/maven/${version}/x64/bin/mvn"
    if [[ -x "${candidate}" ]]; then
      echo "${candidate}"
      return
    fi
  fi

  # Custom location via MAVEN_HOMES (colon-separated list of base dirs)
  # Each dir is expected to contain <version>/bin/mvn
  local IFS=':'
  for base in ${MAVEN_HOMES:-}; do
    candidate="${base}/${version}/bin/mvn"
    if [[ -x "${candidate}" ]]; then
      echo "${candidate}"
      return
    fi
  done
}

# Select the appropriate Maven binary based on project path.
# Maven 4 projects are identified by having "-4/" in their path
# (e.g. plugins/core-4/*, plugins/packaging-4/*).
# The required Maven version is read from <mavenVersion> in pom.xml.
# MAVEN4_VERSION env var can override the auto-detected version.
select_mvn() {
  local project="$1"
  local project_dir="$2"
  if [[ "${project}" == *-4/* ]]; then
    local mvn4_version="${MAVEN4_VERSION:-}"
    if [[ -z "${mvn4_version}" && -r "${project_dir}/pom.xml" ]]; then
      mvn4_version=$(sed -n 's/.*<mavenVersion>\(.*\)<\/mavenVersion>.*/\1/p' "${project_dir}/pom.xml" | head -1)
    fi
    if [[ -z "${mvn4_version}" ]]; then
      echo "WARNING: ${project}: no <mavenVersion> found in pom.xml and MAVEN4_VERSION not set, falling back to system mvn" >&2
      echo "mvn"
      return
    fi
    local mvn4_bin
    mvn4_bin=$(find_mvn_by_version "${mvn4_version}")
    if [[ -n "${mvn4_bin}" ]]; then
      echo "${mvn4_bin}"
      return
    fi
    echo "WARNING: ${project}: Maven ${mvn4_version} not found in any known location, falling back to system mvn" >&2
  fi
  echo "mvn"
}

# Take the operator's personal tool tree OFF the PATH.
#
# launchd runs the harness as "bash -lc", so the LOGIN profile runs and
# prepends ~/bin and ~/bin/local/bycvs -- about 190 personal scripts, some of
# them from the 1990s, several of which shadow real commands. The plist's own
# PATH is correct and is then overridden by the profile.
#
# This is not hypothetical tidiness. ~/bin/local/bycvs/stat is a perl wrapper
# that dies with "Can't locate ctime.pl", so inside every scheduled
# compat-tick BOTH "stat -f %m" and its "stat -c %Y" fallback failed and the
# variant fingerprint's mtime silently became 0 -- visible as the ":0"
# suffixes in var/tick-variants.tsv. The fingerprint degenerated to the
# version string alone, so a Maven distribution REBUILT AT THE SAME VERSION
# (exactly what install-maven-dist produces for the auto@ columns) never
# changed it, and rule (b) never fired for it. An unsound signal, which is
# the most expensive kind of bug this harness has.
#
# Also shadowed there: maven, gradle, groovy, m2, root, java2groovy. The
# harness does not invoke those today; stripping the directory means it does
# not matter if that changes. mvn, java, jq, git, repo, gh and the coreutils
# all resolve correctly and are unaffected.
#
# Done in a bash loop rather than with tr/grep: this file is sourced by every
# script here, and PATH must be sane BEFORE anything external is called.
_cf_clean_path=""
_cf_ifs="${IFS}"
IFS=':'
for _cf_p in ${PATH}; do
  case "${_cf_p}" in
    "${HOME}/bin"|"${HOME}/bin/"*) continue ;;
  esac
  _cf_clean_path="${_cf_clean_path}${_cf_clean_path:+:}${_cf_p}"
done
IFS="${_cf_ifs}"
# Only adopt it if something survived; an empty PATH would be far worse than
# a polluted one.
[[ -n "${_cf_clean_path}" ]] && PATH="${_cf_clean_path}"
export PATH
unset _cf_clean_path _cf_ifs _cf_p

# shellcheck disable=SC2034 disable=SC2154
# root is used in other scripts, dir is injected by the caller
root=$(readlink -f "${dir}/..")
# Central cache base for Maven local repos (.m2, .m2-isolated).
# Defaults to the repo root (unchanged behaviour); set MAVEN_TOOLS_CACHE
# (e.g. ~/wrk/maven via direnv) to share caches across worktrees.
: "${MAVEN_TOOLS_CACHE:=${root}}"

# Read a <property> from this repo's own pom.xml.
#
# The harness pins three third-party versions: the mimir and Develocity build
# extensions it injects into each component, and the jQAssistant it runs. They
# used to be literals in bash, where Dependabot cannot see them -- and they
# rotted accordingly: pom.xml said jqassistant 2.9.1 while the scripts said
# 2.9.0, and every build logged "Please upgrade to Mimir version 0.13.0"
# against our 0.12.0 for weeks.
#
# They now live in pom.xml as real coordinates with the version in a property,
# which Dependabot does follow, and are read back out here. The environment
# variable still wins, so MIMIR_VERSION=x still overrides for one run.
#
# sed and not Maven: this is sourced by every script, including the ones that
# run when Maven itself is the broken thing. The property block is flat, one
# element per line, so a regex is honest here -- and the fallback means a
# malformed or missing pom degrades to the value we had before rather than to
# an empty version string.
pom_property() {
  local name="${1}" fallback="${2:-}" v="" esc
  esc=${name//./\.}
  if [[ -r "${root}/pom.xml" ]]; then
    v=$(sed -n "s|^[[:space:]]*<${esc}>\([^<]*\)</${esc}>[[:space:]]*$|\1|p" \
          "${root}/pom.xml" 2>/dev/null | head -1)
  fi
  [[ -n "${v}" ]] || v="${fallback}"
  printf '%s' "${v}"
}

# Versions of the build extensions injected into each component. Declared in
# pom.xml (see pom_property above); the environment still overrides.
: "${MIMIR_VERSION:=$(pom_property mimir.version 0.12.0)}"
: "${DEVELOCITY_VERSION:=$(pom_property develocity.version 2.6.0)}"
: "${JQA_VERSION:=$(pom_property jqassistant.version 2.9.0)}"
export MIMIR_VERSION DEVELOCITY_VERSION JQA_VERSION
[[ -z "${PROJECTS:-}" ]] && PROJECTS="$(cat "${root}/${MAVEN_PROJECTS_DIR}/.repo/project.list" 2>/dev/null || true)"

# Read non-comment, non-blank lines from a file as a space-separated list.
# Only the FIRST whitespace-separated token of each line is returned, so
# files that carry optional per-line parameters (e.g. flaky-projects.txt:
# "<project> [retries]") still produce a clean project-name list.
# Tolerates files that only contain comments (grep returns 1) and missing
# files without aborting the surrounding set -e / pipefail script.
read_project_list_file() {
  local file="$1"
  [[ -r "${file}" ]] || { echo ""; return; }
  grep -vE '^[[:space:]]*(#|$)' "${file}" 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || true
}

# Look up the per-project retry count from flaky-projects.txt. Lines may
# carry an optional second field (the override), e.g. "misc/wagon 3".
# Falls back to FLAKY_RETRY_DEFAULT when no override is set or the file
# is missing.
get_flaky_retry_count() {
  local project="$1"
  local count="${FLAKY_RETRY_DEFAULT}"
  local file="${root}/flaky-projects.txt"
  [[ -r "${file}" ]] || { echo "${count}"; return; }
  local n
  n=$(awk -v p="${project}" '$1 == p {print $2; exit}' "${file}" 2>/dev/null)
  [[ "${n}" =~ ^[0-9]+$ ]] && count="${n}"
  echo "${count}"
}

# Look up the per-project JDK major version from jdk21-projects.txt. Lines may
# carry an optional second field, e.g. "misc/dist-tool 25"; without one the
# project gets 21, which is what every line meant before the field existed.
#
# The file is still called jdk21-projects.txt: renaming it would have to be
# done in the same commit on every machine that has a checkout, and the name
# describes the common case correctly. The second field is for the projects
# that moved on -- misc/dist-tool raised its enforcer pin from [21,) to [25,)
# some time between 2026-06-21 and 2026-12-19, which is why it was red in all
# six matrix columns: the build died in validate, before Maven version could
# make any difference.
get_project_jdk() {
  local project="$1"
  local file="${root}/jdk21-projects.txt"
  local major="21" n
  [[ -r "${file}" ]] || { echo "${major}"; return; }
  n=$(awk -v p="${project}" '$1 == p {print $2; exit}' "${file}" 2>/dev/null)
  [[ "${n}" =~ ^[0-9]+$ ]] && major="${n}"
  echo "${major}"
}

# The JDK major a build of <project> under <variant> ACTUALLY uses: the
# per-project override when the project is listed in jdk21-projects.txt,
# otherwise the variant's own column from variants.txt.
#
# This exists because the two were reported separately and drifted. The
# override wins over the variant JDK where JAVA_HOME is exported (see the
# proj_javahome line in exec_mvn), but both the console label and the matrix
# cell's "jdk" field read variant_jdk directly -- so the first build of
# misc/dist-tool on JDK 25 passed its RequireJavaVersion [25,) rule and was
# recorded as "jdk": "21". A cell whose provenance contradicts its own result
# is worse than no cell: it is the shape of bug that cost us the 33 phantom
# cells of 2026-10-24 and the stale its-3 greens. One helper, both callers.
effective_jdk() {
  local project="$1" variant="${2:-}" p
  for p in ${JDK21_PROJECTS:-}; do
    if [[ "${p}" == "${project}" ]]; then
      get_project_jdk "${project}"
      return
    fi
  done
  if [[ -n "${variant}" ]]; then
    variant_jdk "${variant}"
  else
    echo ""
  fi
}

# The 40-character commit an installed Maven distribution reports in the first
# line of "mvn -v". Empty when the binary is missing, cannot run, or prints a
# banner without a hash (some repackaged releases do).
#
# This is the only honest answer to "which Maven was this measured against".
# A variant that names a SNAPSHOT pins a moving target: "4.0.0-SNAPSHOT" was
# the same string on 2026-09-22 and six weeks and 127 commits later, which is
# exactly how the m4-40x column came to measure a Maven nobody had asked for
# without a single line of output saying so.
mvn_dist_commit() {
  local mvnbin="${1:-}" out
  [[ -n "${mvnbin}" && -x "${mvnbin}" ]] || return 0
  out=$("${mvnbin}" -v 2>/dev/null) || return 0
  printf '%s' "${out}" | sed -n '1s/.*(\([0-9a-f]\{40\}\)).*/\1/p'
}

# Look up per-project extra Maven CLI arguments from extra-mvn-args.txt.
# Format per line: "<project> <arg1> [<arg2> ...]". Returns the rest of
# the line (everything after the project name) or an empty string.
get_extra_mvn_args() {
  local project="$1"
  local file="${root}/extra-mvn-args.txt"
  [[ -r "${file}" ]] || { echo ""; return; }
  awk -v p="${project}" '$1 == p {$1=""; sub(/^[[:space:]]+/, ""); print; exit}' "${file}" 2>/dev/null
}

# --- Variants (compat matrix) ----------------------------------------------
# A "variant" bundles a Maven binary, its own settings.xml and local repo, an
# optional JDK and an optional source branch, all rooted under the
# self-contained directory ${root}/variants/<name>/. Variants are declared in
# variants.txt (columns: <name> <mvn-version> [jdk] [branch]; # and blank
# lines ignored; "-" means "unset" for the optional jdk/branch columns).
#
# These helpers are PURE lookups with no side effects -- exec_mvn wires them
# into the build only when VARIANT is set, so sourcing this file changes
# nothing for normal (variant-less) runs.

# Self-contained root directory of a variant.
variant_root() {
  echo "${root}/variants/$1"
}

# Look up a single column for a variant from variants.txt.
#   variant_field <name> <col>     col: 2=mvn-version 3=jdk 4=branch
# Echoes the empty string if the variant or field is absent, or the field is
# the "-" sentinel.
variant_field() {
  local name="$1" col="$2"
  local file="${root}/variants.txt"
  [[ -r "${file}" ]] || { echo ""; return; }
  local val
  val=$(awk -v n="${name}" -v c="${col}" '$1 == n {print $c; exit}' "${file}" 2>/dev/null)
  [[ "${val}" == "-" ]] && val=""
  echo "${val}"
}

# --- Per-project variant restriction ---------------------------------------
# Variants a project may run against, or "" for "all of them". See
# project-variants.txt for why core/3.x/its-3 is restricted.
project_variants_for() {
  local project="$1" file="${root}/project-variants.txt"
  [[ -r "${file}" ]] || { echo ""; return 0; }
  awk -v p="${project}" '
    $1 == p { $1 = ""; sub(/^[[:space:]]+/, ""); print; exit }
  ' "${file}" 2>/dev/null
}

# True when <variant> may run <project>.
project_allows_variant() {
  local project="$1" variant="$2" allowed
  allowed=$(project_variants_for "${project}")
  [[ -z "${allowed// /}" ]] && return 0        # unrestricted
  case " ${allowed} " in *" ${variant} "*) return 0 ;; esac
  return 1
}

# --- Cell timeouts ---------------------------------------------------------
# GNU coreutils timeout, under either name. Verified on godestorm (9.11) to
# kill the whole PROCESS GROUP, which is what matters here: a Maven IT forks
# mvn -> java -> mvn, and signalling only the direct child would leave the
# java processes running (we watched six of them linger). setsid is absent on
# macOS, so relying on timeout's own group handling is the portable route.
timeout_bin() {
  local b
  for b in timeout gtimeout; do
    if command -v "${b}" >/dev/null 2>&1; then command -v "${b}"; return 0; fi
  done
  return 1
}

# Seconds allowed for one cell of <project>, or "" for unlimited. Returns ""
# unless the caller opted in via CELL_TIMEOUT, so run-maven and the nightly
# keep their unlimited behaviour untouched.
cell_timeout_for() {
  local project="$1" file="${root}/cell-timeouts.txt" v=""
  [[ -n "${CELL_TIMEOUT:-}" ]] || { echo ""; return 0; }
  if [[ -r "${file}" ]]; then
    v=$(awk -v p="${project}" '$1 == p { print $2; exit }' "${file}" 2>/dev/null)
  fi
  [[ -n "${v}" ]] || v="${CELL_TIMEOUT}"
  printf '%s\n' "${v}"
}

# --- Version resolution ("auto") -------------------------------------------
# A SNAPSHOT variant pinned by hand goes stale the moment upstream releases:
# 3.10.0 shipped, maven-3.10.x moved to 3.10.1-SNAPSHOT, and our pinned
# "3.10.0-SNAPSHOT" silently matched nothing -- the m3-10x column stood empty
# for days while every tick reported "no Maven resolved".
#
# So SNAPSHOT versions are not pinned any more; they are read from the source
# that defines them. "auto" in a version column means "whatever this project
# declares". A release that advances the branch to the next bugfix SNAPSHOT is
# then picked up on the next tick, with no manifest edit and no staleness --
# and it covers a minor or major bump too, which incrementing a patch number
# would miss.
#
# Released versions stay pinned: they are deliberate fixed reference points.

# Project version from a POM: the first <version> outside <parent>. A project
# that declares none inherits the parent's, exactly as Maven resolves it.
pom_project_version() {
  local pom="$1" v=""
  [[ -r "${pom}" ]] || return 1
  # One awk, no pipeline: a "grep -m1" downstream would SIGPIPE the producer
  # and, under pipefail, turn this into a failure (bitten twice already).
  v=$(awk '
    /<parent>/        { inparent = 1 }
    /<\/parent>/      { inparent = 0; next }
    !inparent && match($0, /<version>[^<]*<\/version>/) {
      s = substr($0, RSTART, RLENGTH); gsub(/<[^>]*>/, "", s); print s; exit
    }' "${pom}" 2>/dev/null)
  if [[ -z "${v}" ]]; then
    v=$(awk '
      /<parent>/ { inparent = 1 }
      inparent && match($0, /<version>[^<]*<\/version>/) {
        s = substr($0, RSTART, RLENGTH); gsub(/<[^>]*>/, "", s); print s; exit
      }
      /<\/parent>/ { inparent = 0 }' "${pom}" 2>/dev/null)
  fi
  [[ -n "${v}" ]] || return 1
  printf '%s\n' "${v}"
}

# Same, but straight from a git ref -- no worktree needed. Used for a branch
# the manifest does not check out, where asking the working tree is impossible
# because the worktree is named after the very version we are resolving.
git_pom_version() {
  local repo="$1" ref="$2" tmp v
  git -C "${repo}" rev-parse --verify --quiet "${ref}" >/dev/null 2>&1 || return 1
  tmp=$(mktemp) || return 1
  if git -C "${repo}" show "${ref}:pom.xml" > "${tmp}" 2>/dev/null; then
    v=$(pom_project_version "${tmp}") || v=""
  fi
  rm -f "${tmp}"
  [[ -n "${v:-}" ]] || return 1
  printf '%s\n' "${v}"
}

# resolve_version <spec> [<project>] [<branch>]
#   <spec> is a literal version, "auto", or "auto@<project path>".
# Prints the concrete version, or nothing (rc 1) when it cannot be resolved --
# callers must treat that as "skip this column", never as a usable version.
resolve_version() {
  local spec="$1" project="${2-}" branch="${3-}" comp v
  case "${spec}" in
    auto@*) project="${spec#auto@}" ;;
    auto)   : ;;
    *)      printf '%s\n' "${spec}"; return 0 ;;
  esac
  if [[ -z "${project}" ]]; then
    echo "resolve_version: '${spec}' names no project to read the version from" >&2
    return 1
  fi
  comp="${root}/${MAVEN_PROJECTS_DIR:-maven}/${project}"
  if [[ -n "${branch}" && "${branch}" != "-" ]]; then
    v=$(git_pom_version "${comp}" "origin/${branch}") || v=""
  else
    v=$(pom_project_version "${comp}/pom.xml") || v=""
  fi
  if [[ -z "${v}" ]]; then
    echo "resolve_version: cannot read a version from ${project}${branch:+ (origin/${branch})}" >&2
    return 1
  fi
  # Guard against a parse that drifted: a version has a digit and no space.
  if [[ "${v}" != *[0-9]* || "${v}" == *[[:space:]]* ]]; then
    echo "resolve_version: '${v}' from ${project} does not look like a version" >&2
    return 1
  fi
  printf '%s\n' "${v}"
}

# The variant's CONCRETE Maven version (resolving "auto@<project>").
variant_version() {
  resolve_version "$(variant_field "$1" 2)" "" "" 2>/dev/null || echo ""
}

# True if <name> is a declared variant (has a row in variants.txt).
variant_exists() {
  [[ -n "$(variant_field "$1" 2)" ]]
}

# Resolve the mvn binary for a variant, in order:
#   1. variant-local  variants/<name>/maven/bin/mvn  (symlink or built distro)
#   2. find_mvn_by_version <variant mvn-version>
# Echoes the resolved path, or the empty string if neither resolves.
variant_mvn() {
  local name="$1"
  local local_mvn
  local_mvn="$(variant_root "${name}")/maven/bin/mvn"
  if [[ -x "${local_mvn}" ]]; then
    echo "${local_mvn}"
    return
  fi
  local version
  version=$(variant_version "${name}")
  [[ -n "${version}" ]] && find_mvn_by_version "${version}"
}

# Resolve the settings.xml for a variant: its own if present, else fall back
# to the shared ${SETTINGS} template.
variant_settings() {
  local name="$1"
  local s
  s="$(variant_root "${name}")/settings.xml"
  if [[ -r "${s}" ]]; then
    echo "${s}"
  else
    echo "${SETTINGS}"
  fi
}

# Resolve the local Maven repository for a variant (its own repository/ dir).
variant_repo_local() {
  echo "$(variant_root "$1")/repository"
}

# Resolve the JDK major version for a variant (column 3); empty = use default.
variant_jdk() {
  variant_field "$1" 3
}

# Resolve a JAVA_HOME for a JDK major version, preferring SDKman. Picks the
# highest installed build of that major from the preferred vendor (default
# Temurin), e.g. major 21 -> 21.0.10-tem. Echoes the home dir, or the empty
# string if none is found.
#
# The vendor filter exists to keep other vendors OUT, not to support them:
# nothing here targets GraalVM, Zulu or Amazon, but builds of all three sit in
# ~/.sdkman next to Temurin, and a plain "sort -V | tail" hands the build to
# whoever happens to ship the highest patch level. Falls back to any vendor
# rather than returning nothing.
find_java_home() {
  local major="$1" vendor="${2:-tem}"
  [[ -z "${major}" ]] && return
  local base="${HOME}/.sdkman/candidates/java"
  [[ -d "${base}" ]] || return
  local best
  best=$(ls -1 "${base}" 2>/dev/null | grep -E "^${major}([.-]|$)" | grep -E -- "-${vendor}\$" | sort -V | tail -1)
  [[ -z "${best}" ]] && best=$(ls -1 "${base}" 2>/dev/null | grep -E "^${major}([.-]|$)" | sort -V | tail -1)
  [[ -n "${best}" ]] && echo "${base}/${best}"
}

# Load default EXCLUDE_PROJECTS from exclude-projects.txt unless the caller
# has explicitly set the variable (including to the empty string, which
# disables exclusion entirely).
if [[ -z "${EXCLUDE_PROJECTS+x}" ]]; then
  EXCLUDE_PROJECTS=$(read_project_list_file "${root}/exclude-projects.txt")
fi

# Load default DEVELOCITY_SKIP_PROJECTS from develocity-skip-projects.txt.
# Same convention as EXCLUDE_PROJECTS: unset -> read file; empty string -> off.
if [[ -z "${DEVELOCITY_SKIP_PROJECTS+x}" ]]; then
  DEVELOCITY_SKIP_PROJECTS=$(read_project_list_file "${root}/develocity-skip-projects.txt")
fi

# Load default FLAKY_PROJECTS from flaky-projects.txt.
# Same convention as above. FLAKY_RETRY_DEFAULT controls how many automatic
# retries listed projects get when no --retry override is in effect.
if [[ -z "${FLAKY_PROJECTS+x}" ]]; then
  FLAKY_PROJECTS=$(read_project_list_file "${root}/flaky-projects.txt")
fi
: "${FLAKY_RETRY_DEFAULT:=2}"

# Load default ISOLATED_M2_PROJECTS from isolated-m2-projects.txt.
# Projects on this list get a dedicated local Maven repository
# (${root}/.m2-isolated/<slug>/) instead of the shared M2_REPO,
# isolating their fork-happy IT infrastructures.
if [[ -z "${ISOLATED_M2_PROJECTS+x}" ]]; then
  ISOLATED_M2_PROJECTS=$(read_project_list_file "${root}/isolated-m2-projects.txt")
fi

# Load default LRM_SPLIT_SKIP_PROJECTS from lrm-split-skip-projects.txt.
# Projects on this list get -Daether.enhancedLocalRepository.split=false
# AND auto-isolation (so their flat-layout artefacts stay contained).
if [[ -z "${LRM_SPLIT_SKIP_PROJECTS+x}" ]]; then
  LRM_SPLIT_SKIP_PROJECTS=$(read_project_list_file "${root}/lrm-split-skip-projects.txt")
fi

# Load default JDK21_PROJECTS from jdk21-projects.txt. Projects on this list
# get JAVA_HOME pointed at a Java 21 SDKman candidate (configurable via the
# JDK21_HOME env var, default: ~/.sdkman/candidates/java/21.0.10-tem). Used
# for the small set of projects whose source code requires Java 21 while the
# rest of the reactor runs on a lower JDK -- e.g. misc/dist-tool depends on
# HttpClient.AutoCloseable (JDK 21 source feature), and core/resolver
# enforces [21,) on its build environment regardless of bytecode target.
# Components that must never get our generated .mvn/extensions.xml. See
# no-extensions-projects.txt for why a forking IT suite cannot have one.
if [[ -z "${NO_EXTENSIONS_PROJECTS+x}" ]]; then
  NO_EXTENSIONS_PROJECTS=$(read_project_list_file "${root}/no-extensions-projects.txt")
fi

if [[ -z "${JDK21_PROJECTS+x}" ]]; then
  JDK21_PROJECTS=$(read_project_list_file "${root}/jdk21-projects.txt")
fi
# Resolved, not pinned: a literal default silently rots as soon as a newer
# 21.0.x is installed, and every machine then builds against a different JDK.
: "${JDK21_HOME:=$(find_java_home 21)}"

# Baseline JDK for everything that does not carry a per-variant or per-project
# override. Without this the pipeline inherits SDKman's "current", which is a
# per-machine, mutable symlink -- godecane pointed at 25.0.4-tem while
# godestorm pointed at 17.0.7-tem, so the same commit built against different
# JDKs. .sdkmanrc cannot fill this role: "sdk env" only fires from an
# interactive shell hook and never under launchd.
#
# Pin the MAJOR version, resolve the patch level. Set JQA_JDK_HOME to override
# the lookup entirely.
: "${JQA_JDK_MAJOR:=25}"
: "${JQA_JDK_VENDOR:=tem}"
: "${JQA_JDK_HOME:=$(find_java_home "${JQA_JDK_MAJOR}" "${JQA_JDK_VENDOR}")}"
if [[ -n "${JQA_JDK_HOME}" ]]; then
  export JAVA_HOME="${JQA_JDK_HOME}"
  export PATH="${JAVA_HOME}/bin:${PATH}"
else
  echo "WARNING: no JDK ${JQA_JDK_MAJOR} (${JQA_JDK_VENDOR}) under ~/.sdkman;" >&2
  echo "         falling back to inherited JAVA_HOME=${JAVA_HOME:-<unset>}" >&2
fi

# Filter PROJECTS by EXCLUDE_PROJECTS, preserving order. The exclude list
# applies to both the default project.list and a user-supplied PROJECTS
# value -- explicit override via EXCLUDE_PROJECTS="" disables filtering.
if [[ -n "${EXCLUDE_PROJECTS// /}" ]]; then
  excluded_list=""
  filtered=""
  for project in ${PROJECTS}; do
    skip=false
    for excl in ${EXCLUDE_PROJECTS}; do
      [[ "${project}" == "${excl}" ]] && skip=true && break
    done
    if ${skip}; then
      excluded_list+="${project} "
    else
      filtered+="${project} "
    fi
  done
  if [[ -n "${excluded_list}" ]]; then
    echo "Excluding project(s) via EXCLUDE_PROJECTS: ${excluded_list% }" >&2
  fi
  PROJECTS="${filtered% }"
fi

noof_projects=$(echo "${PROJECTS}" | wc -w | sed -e 's/ //g')
counter=0

# Only set maven.repo.local if not already configured in MAVEN_OPTS
MAVEN_REPO_LOCAL_OPT=""
if [[ ! "${MAVEN_OPTS:-}" =~ maven.repo.local ]]; then
  MAVEN_REPO_LOCAL_OPT="-Dmaven.repo.local=${MAVEN_TOOLS_CACHE}/.m2/repository"
fi

# Enable Maven Resolver's Enhanced LRM split mode (resolver 1.9+ / 2.x).
# Layout: ${maven.repo.local}/{installed,cached}/{releases,snapshots}/
# Lets us purge installed/snapshots/ cleanly without nuking the cached
# Maven Central artifacts, and makes the kind of cross-pollution that
# caused the mvnd/resolver-2.0.18 mystery directly visible in the layout
# (a locally-built SNAPSHOT lives in installed/snapshots/, a downloaded
# Central artifact in cached/releases/ -- never mixed).
#
# Properties go into MAVEN_OPTS (not just our own mvn CLI) so child
# Maven processes spawned by maven-invoker-plugin (in integration
# tests of core/3.x/its-3, core/3.x/resolver-1, ...) inherit them.
# JVM system properties don't propagate to child Java processes;
# env vars do, and MAVEN_OPTS is what every mvn shell launcher reads.
#
# Set MAVEN_LRM_SPLIT=false to opt out.
#
# "Opt out" has to REMOVE the properties, not merely decline to add them.
# MAVEN_OPTS is inherited, and the only caller that opts out -- run-compat-matrix
# (66e3a2b) -- is started by compat-tick, which sources this file FIRST and
# therefore exports split=true before the matrix can set the flag. The old
# "add only when absent" test then saw the properties already there and left
# them alone, so MAVEN_LRM_SPLIT=false was a no-op for every scheduled matrix
# run. It worked only when run-compat-matrix was started from a clean shell,
# which is how every A/B measurement behind 66e3a2b was taken -- and never how
# the nightly runs it.
#
# Measured on godestorm 2026-10-21: core/maven installed
# maven-api-core:4.1.0-SNAPSHOT into repository/installed/snapshots/, while the
# forked core-it-suite read the same repository as a FLAT maven.repo.local.tail
# and could not find it -- 605 of 1094 ITs in error, identically on all six
# variants, which is what gave the cells the look of a Maven incompatibility.
strip_lrm_split_opts() {
  export MAVEN_OPTS="$(printf '%s' "${MAVEN_OPTS:-}" \
    | sed -E 's/-Daether\.enhancedLocalRepository\.(split|splitLocal|splitRemote)=[A-Za-z]*//g' \
    | tr -s ' ')"
}
if [[ "${MAVEN_LRM_SPLIT:-true}" == "true" ]]; then
  if [[ ! "${MAVEN_OPTS:-}" =~ aether\.enhancedLocalRepository\.split ]]; then
    export MAVEN_OPTS="${MAVEN_OPTS:-} -Daether.enhancedLocalRepository.split=true -Daether.enhancedLocalRepository.splitLocal=true -Daether.enhancedLocalRepository.splitRemote=true"
  fi
else
  strip_lrm_split_opts
fi

# --- Develocity: off in the harness -----------------------------------------
# Forced off even when the environment says otherwise -- USE_DEVELOCITY=true
# is exported from the login profile, and the extension has broken our builds
# three different ways in a single day:
#
#   * 1.23 reflected on SurefireMojo#generateTestClasspath, a signature that
#     surefire 3.6.0 dropped, and killed the Maven core builds outright. That
#     one 2.6.0 fixes.
#   * "Internal error ... junitPlatformArtifact is null" on surefire's own
#     build. Measured version-independently: 1.23 and 2.6.0 behave the same,
#     while mimir alone produces zero such errors.
#   * "Internal error ... event METADATA_RESOLVED
#     eu.maveniverse.maven.mimir:daemon-slim" inside FORKED integration-test
#     builds, which aborts the outer build AFTER its tests have already
#     passed. Measured on maven-gpg-plugin: with Develocity the cell fails,
#     without it the very same cell is ok -- 13 of 13 ITs green and 85
#     signatures actually produced.
#
# We do not read the build scans here, so the extension is pure cost. Filed in
# maven-bugfixing/queue; HARNESS_DEVELOCITY=true opts back in, which is exactly
# what reproducing those defects needs.
if [[ "${HARNESS_DEVELOCITY:-false}" != "true" ]]; then
  if [[ "${USE_DEVELOCITY:-false}" == "true" ]]; then
    echo "NOTE: Develocity disabled by the harness (HARNESS_DEVELOCITY=true re-enables it)" >&2
  fi
  USE_DEVELOCITY=false
fi
export USE_DEVELOCITY

# List workspace pollution for a single project on stdout (one item per line,
# path relative to the project directory).
#
# An item is considered pollution if it would trip Apache RAT or otherwise
# leak into the build despite not being part of the project's source tree:
#   - jqassistant/store/  (leftover from earlier central-mode jQA runs)
#   - untracked root-level files that the project's own .gitignore does
#     NOT exclude. Files matched by the project .gitignore (e.g. shade's
#     dependency-reduced-pom.xml) are expected build outputs that
#     maven-parent's RAT config already accepts -- they are not pollution.
#     Files matched only by the *user's global* gitignore (e.g. .sdkmanrc)
#     still count: RAT does not honor any gitignore so they trip license
#     checks.
#   - .mvn/develocity.xml and .mvn/extensions.xml that are byte-identical
#     to our Develocity template AND USE_DEVELOCITY is not currently active
#     (stale hardlinks from earlier USE_DEVELOCITY=true runs). Project-owned
#     .mvn/extensions.xml stays untouched.
#
# target/ is excluded: clean verify will handle it; listing it would be noisy.
list_workspace_pollution() {
  local project_dir="$1"
  [[ -d "${project_dir}/jqassistant/store" ]] && echo "jqassistant/store"
  if [[ "${USE_DEVELOCITY:-false}" != "true" ]]; then
    for f in develocity.xml extensions.xml; do
      local own="${project_dir}/.mvn/${f}"
      local tmpl="${root}/develocity/${f}"
      if [[ -f "${own}" && -f "${tmpl}" ]] && cmp -s "${own}" "${tmpl}"; then
        echo ".mvn/${f}"
      fi
    done
  fi
  if git -C "${project_dir}" rev-parse --git-dir >/dev/null 2>&1; then
    local candidates
    candidates=$(git -C "${project_dir}" ls-files --others -z 2>/dev/null \
      | tr '\0' '\n' \
      | grep -v '/' \
      | grep -vx 'target' \
      || true)
    [[ -z "${candidates}" ]] && return
    while IFS= read -r f; do
      [[ -z "${f}" ]] && continue
      # check-ignore exits 0 if a gitignore rule matches; setting
      # core.excludesFile=/dev/null disables the user's global gitignore,
      # so only the project's own .gitignore counts. Matching files are
      # expected build outputs and skipped.
      if ! git -C "${project_dir}" \
            -c core.excludesFile=/dev/null \
            check-ignore -q "${f}" 2>/dev/null; then
        echo "${f}"
      fi
    done <<< "${candidates}"
  fi
}

# Pre-flight check across all PROJECTS. With do_clean="true", removes any
# pollution found and prints a report. Otherwise prints the findings and
# exits non-zero so the caller can fix things before kicking off a build.
check_workspaces() {
  local do_clean="$1"
  local polluted=0
  local report=""
  for project in ${PROJECTS}; do
    local project_dir="${root}/${MAVEN_PROJECTS_DIR}/${project}"
    [[ ! -d "${project_dir}" ]] && continue
    [[ ! -r "${project_dir}/pom.xml" ]] && continue
    local items
    items=$(list_workspace_pollution "${project_dir}")
    [[ -z "${items}" ]] && continue
    polluted=$((polluted + 1))
    report+="  ${project}:"$'\n'
    while IFS= read -r item; do
      report+="    ${item}"$'\n'
      if [[ "${do_clean}" == "true" ]]; then
        /bin/rm -rf "${project_dir:?}/${item}"
      fi
    done <<< "${items}"
  done
  [[ ${polluted} -eq 0 ]] && return 0
  if [[ "${do_clean}" == "true" ]]; then
    echo "Cleaned workspace pollution in ${polluted} project(s):" >&2
    printf '%s' "${report}" >&2
  else
    echo "ERROR: workspace pollution detected in ${polluted} project(s)." >&2
    echo "       The following items would trip RAT or pollute the build:" >&2
    printf '%s' "${report}" >&2
    echo "       Re-run with '--clean' as the first argument to remove them." >&2
    exit 1
  fi
}

exec_mvn() {
  # All positional args go into LOCAL variables. Without `local`, opts
  # in particular accumulates per-project flags (-Daether..., -Dmaven.
  # repo.local=...isolated/<slug>) across loop iterations: the global
  # opts the caller still references gets mutated by each call, so
  # project N inherits the flags of projects 1..N-1.
  local project=$1
  shift
  local task=$1
  shift
  local counter=$1
  shift
  local opts=$1
  shift
  local goals=${*}

  # Full path to project directory (under MAVEN_PROJECTS_DIR)
  project_dir="${root}/${MAVEN_PROJECTS_DIR}/${project}"

  # --- Variant context (compat matrix) -------------------------------------
  # When VARIANT is set, override the Maven binary, settings, local repo, log
  # root and JDK from the named variant (see variants.txt). Without VARIANT
  # every var below keeps its historical default, so behaviour is unchanged.
  local variant="${VARIANT:-}"
  local v_logroot="${root}/logs"
  local v_settings="${SETTINGS}"
  local v_iso_root="${MAVEN_TOOLS_CACHE}/.m2-isolated"
  local v_repo=""            # empty => keep the caller-provided maven.repo.local
  local v_javahome=""
  if [[ -n "${variant}" ]]; then
    if ! variant_exists "${variant}"; then
      echo "${project} (${counter}/${noof_projects}) skipped: VARIANT '${variant}' not declared in variants.txt" >&2
      return
    fi
    local v_root
    v_root="$(variant_root "${variant}")"
    v_logroot="${v_root}/logs"
    v_settings="$(variant_settings "${variant}")"
    v_iso_root="${v_root}/repository/isolated"
    v_repo="${v_root}/repository"
    v_javahome="$(find_java_home "$(variant_jdk "${variant}")")"
  fi

  if ! test -r "${project_dir}/pom.xml" && eval "${ONLY_MAVEN}"; then
    echo "${project} is not a Maven project (${counter}/${noof_projects})"
    return
  fi

  test ! -d "${project_dir}" && echo "${project} does not exist" >&2 && return
  mkdir -p "${v_logroot}/${project}"

  # Variant base local repo: override the caller's -Dmaven.repo.local. A
  # per-project isolated repo (appended later) still wins over this.
  if [[ -n "${variant}" ]]; then
    opts="${opts} -Dmaven.repo.local=${v_repo}"
  fi

  # When 'clean' is part of the requested goals, recursively wipe
  # build-output target/ directories before invoking Maven. Apache
  # Maven aggregator POMs (inherited from maven-parent) run
  # apache-rat-plugin in the process-resources phase, BEFORE child
  # modules get their own `clean`. Stale target/ content from previous
  # local builds then trips RAT in the aggregator. Upstream CI doesn't
  # see this because fresh runners start with empty workspaces.
  #
  # Exclude target/ directories under */src/* -- several Maven plugin
  # projects ship mock-project fixtures (with their own target/) under
  # src/test/resources/ that the tests rely on. Wiping those breaks
  # maven-install-plugin, maven-rar-plugin, maven-clean-plugin, and
  # friends.
  if [[ " ${goals} " == *" clean "* ]]; then
    # Restore write permission before deleting. rm -rf cannot remove a file
    # whose PARENT directory lacks the write bit, and it fails silently here
    # because of the "|| true" below -- so such a leftover survives every
    # sweep. maven-clean-plugin's own "read-only" IT creates exactly that: a
    # dr-xr-xr-x directory holding read-only.properties. One had been sitting
    # in the tree since 2026-06-07, and it made every build of BOTH clean
    # plugin checkouts die in the clean phase itself:
    #   Failed to clean project: Failed to delete
    #     target/it/read-only/target/read-only-dir/read-only.properties
    # That is 12 red cells (2 projects x 6 variants), on every column, with
    # nothing Maven-specific about it. Upstream CI never sees it, because a
    # fresh runner starts empty. Measured: after chmod -R u+w the same clean
    # succeeds in 3.4s.
    find "${project_dir}" -type d -name target -not -path '*/src/*' -prune \
      -exec /bin/chmod -R u+w {} + 2>/dev/null || true
    find "${project_dir}" -type d -name target -not -path '*/src/*' -prune -exec /bin/rm -rf {} + 2>/dev/null || true
    # maven-shade-plugin writes dependency-reduced-pom.xml into the MODULE
    # ROOT, not into target/, so neither "mvn clean" nor the sweep above
    # removes it. On a persistent workspace it survives, and apache-rat then
    # counts it as an unapproved license and fails the build. Proven on
    # core/mvnd: rat.txt named "! /dependency-reduced-pom.xml" as the single
    # UNAPPROVED entry, and the same build passed once the file was moved
    # away (rc 1 -> 0, one variable changed). Upstream CI never sees this --
    # a fresh runner starts empty. Nine such leftovers were sitting in the
    # tree, among them surefire and its-3, both also red.
    #
    # Safe to delete: the file is gitignored and shade regenerates it. The
    # src/ exclusion matters as much as it does above -- apache-resources
    # ships one as a deliberate test fixture under src/test/resources.
    find "${project_dir}" -name dependency-reduced-pom.xml -not -path '*/src/*' -exec /bin/rm -f {} + 2>/dev/null || true
  fi

  # Inject a transient .mvn/extensions.xml with the build extensions we want:
  # mimir (Maven Central resolver cache, shared at ~/.mimir) unless
  # USE_MIMIR=false, plus Develocity when USE_DEVELOCITY=true. We *generate*
  # the file (instead of hardlinking a single template) so both can coexist.
  # Projects that ship their own *tracked* .mvn/extensions.xml are left
  # untouched -- overwriting would corrupt tracked content (e.g. surefire's
  # mostly-commented template, Maven 4 core's build-cache extensions).
  # core/maven never gets extensions (its bootstrap build breaks with them).
  ext=""
  local want_mimir="false" want_dev="false"
  [[ "${USE_MIMIR:-true}" == "true" ]] && want_mimir="true"
  [[ "${USE_DEVELOCITY:-false}" == "true" ]] && want_dev="true"
  local no_ext="false" nep
  for nep in ${NO_EXTENSIONS_PROJECTS:-}; do
    if [[ "${project}" == "${nep}" ]]; then
      no_ext="true"
      break
    fi
  done
  if [[ "${no_ext}" == "true" ]]; then
    # Remove a file an EARLIER run generated, or the opt-out achieves nothing:
    # the file is gitignored, so it survives in the working tree indefinitely
    # and Maven keeps finding it. Only ever an untracked one -- a project that
    # ships its own tracked .mvn/extensions.xml keeps it, exactly as in the
    # branch below.
    local own_ext="${project_dir}/.mvn/extensions.xml"
    if [[ -f "${own_ext}" ]] && \
       ! git -C "${project_dir}" ls-files --error-unmatch .mvn/extensions.xml >/dev/null 2>&1; then
      rm -f "${own_ext}"
      ext=" (no extension; removed a generated one)"
    else
      ext=" (no extension)"
    fi
  elif [[ "${want_mimir}" == "true" || "${want_dev}" == "true" ]]; then
    local own_ext="${project_dir}/.mvn/extensions.xml"
    if [[ -f "${own_ext}" ]] && \
       git -C "${project_dir}" ls-files --error-unmatch .mvn/extensions.xml >/dev/null 2>&1; then
      ext=" (extensions skipped: project ships tracked .mvn/extensions.xml)"
    else
      mkdir -p "${project_dir}/.mvn"
      # Break any pre-existing hardlink (older runs hardlinked the template
      # here) so the redirect below cannot truncate our source template.
      rm -f "${own_ext}"
      {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<!-- GENERATED by maven-tools (transient, do not commit) -->'
        echo '<extensions>'
        if [[ "${want_mimir}" == "true" ]]; then
          printf '  <extension>\n    <groupId>eu.maveniverse.maven.mimir</groupId>\n    <artifactId>extension3</artifactId>\n    <version>%s</version>\n  </extension>\n' "${MIMIR_VERSION}"
        fi
        if [[ "${want_dev}" == "true" ]]; then
          printf '  <extension>\n    <groupId>com.gradle</groupId>\n    <artifactId>develocity-maven-extension</artifactId>\n    <version>%s</version>\n  </extension>\n' "${DEVELOCITY_VERSION}"
        fi
        echo '</extensions>'
      } > "${own_ext}"
      # Develocity also needs its config file alongside the extension.
      [[ "${want_dev}" == "true" ]] && ln -f "${root}/develocity/develocity.xml" "${project_dir}/.mvn/" 2>/dev/null || true
      local exmsg=""
      [[ "${want_mimir}" == "true" ]] && exmsg="${exmsg} mimir"
      [[ "${want_dev}" == "true" ]] && exmsg="${exmsg} develocity"
      ext=" (extensions:${exmsg} )"
    fi
  fi

  # Per-project Develocity deactivation: append -Ddevelocity.deactivate=true
  # for projects listed in DEVELOCITY_SKIP_PROJECTS. Works even if the
  # extension is loaded transitively (parent POM, SDKman, auto-injection).
  for skip_p in ${DEVELOCITY_SKIP_PROJECTS:-}; do
    if [[ "${project}" == "${skip_p}" ]]; then
      opts="${opts} -Ddevelocity.deactivate=true"
      ext="${ext} (Develocity deactivated)"
      break
    fi
  done

  # Per-project LRM split-skip: some projects have tests hard-coded to
  # the flat local-repo layout (e.g. plexus/components/compiler's
  # AspectJCompilerTest asserts on ${maven.repo.local}/commons-lang/...).
  # Disable Enhanced LRM split via CLI -D (overrides the MAVEN_OPTS
  # exported true). Force auto-isolation so the resulting flat-layout
  # artefacts do not pollute the shared M2_REPO.
  local force_isolation=false
  local split_skip=false
  for split_skip_p in ${LRM_SPLIT_SKIP_PROJECTS:-}; do
    if [[ "${project}" == "${split_skip_p}" ]]; then
      opts="${opts} -Daether.enhancedLocalRepository.split=false"
      ext="${ext} (LRM split disabled)"
      force_isolation=true
      split_skip=true
      break
    fi
  done

  # Per-project isolated local Maven repository: for projects whose
  # IT infrastructures spawn fresh Maven / daemon processes that
  # bypass MAVEN_OPTS and pollute the shared M2_REPO with flat-layout
  # artifacts (mvnd, Maven integration testing, ...), and implicitly
  # for any project on the LRM split-skip list above. CLI
  # -Dmaven.repo.local overrides whatever MAVEN_OPTS configured.
  local is_isolated=${force_isolation}
  if ! ${is_isolated}; then
    for isolated_p in ${ISOLATED_M2_PROJECTS:-}; do
      if [[ "${project}" == "${isolated_p}" ]]; then
        is_isolated=true
        break
      fi
    done
  fi
  if ${is_isolated}; then
    local iso_path="${v_iso_root}/${project//\//--}"
    mkdir -p "${iso_path}"
    opts="${opts} -Dmaven.repo.local=${iso_path}"
    ext="${ext} (isolated M2)"
  fi

  # Per-project extra Maven CLI arguments from extra-mvn-args.txt.
  # Catch-all for one-off flags like -Dsurefire.timeout=600 for projects
  # whose forked test JVMs need a leash.
  local extra_args
  extra_args=$(get_extra_mvn_args "${project}")
  if [[ -n "${extra_args}" ]]; then
    opts="${opts} ${extra_args}"
  fi

  # Per-project JDK override (independent of the variant mechanism). For the
  # handful of projects whose source code or build enforcement requires a
  # newer JDK than the rest of the reactor runs on. The major comes from the
  # optional second field in jdk21-projects.txt and defaults to 21.
  #
  # JDK21_HOME is still honoured for major 21, so an operator who points it
  # somewhere specific keeps that; anything else is resolved the same way
  # JDK21_HOME itself is, by find_java_home, rather than pinned to a literal
  # patch level that rots on the next install.
  local proj_javahome="" proj_jdk=""
  for j21p in ${JDK21_PROJECTS:-}; do
    if [[ "${project}" == "${j21p}" ]]; then
      proj_jdk=$(get_project_jdk "${project}")
      if [[ "${proj_jdk}" == "21" ]]; then
        proj_javahome="${JDK21_HOME}"
      else
        proj_javahome=$(find_java_home "${proj_jdk}")
      fi
      if [[ -z "${proj_javahome}" ]]; then
        echo "WARNING: ${project} wants JDK ${proj_jdk} but no such SDKman candidate is installed;" >&2
        echo "         building it on the default JDK, which is what it is pinned against" >&2
      else
        ext="${ext} (JDK ${proj_jdk})"
      fi
      break
    fi
  done

  mvn_info=""
  if [[ -n "${variant}" ]]; then
    # Variant runs use the variant's Maven, deliberately ignoring any project
    # mvnw wrapper (the whole point is testing a chosen Maven version).
    mvn="$(variant_mvn "${variant}")"
    if [[ -z "${mvn}" ]]; then
      # Do NOT fall back to the system Maven. A variant IS a Maven version, so
      # running the cell with some other one produces a result labelled with a
      # version it never used -- a wrong number, which is worse than a missing
      # one. Observed on godestorm on 2026-10-07: three of eight columns ran
      # against the system Maven for a whole matrix pass and reported cells as
      # dpv-40, dpv-41 and m4-rc6 regardless.
      #
      # Skipping leaves the cell empty, which the matrix renders as "no result
      # yet" -- honest, and visible.
      echo "SKIP variant ${variant}: no Maven resolved (need variants/${variant}/maven or installed $(variant_version "${variant}"))" >&2
      return 2
    fi
    # Maven 4 refuses a -P profile that does not exist; Maven 3 only warns.
    # Measured on plexus-compiler, which declares no run-its profile anywhere
    # (its ITs are bound to verify unconditionally), JDK 21, validate -N:
    #   4.0.0-rc-7  -Prun-its  -> rc 1, "[ERROR] The requested profiles
    #                             [run-its] ... MissingProfilesException"
    #   4.0.0-rc-7  -P?run-its -> rc 0, downgraded to "[INFO] The requested
    #                             optional profiles [run-its] ..."
    #   3.9.16      -Prun-its  -> rc 0, [WARNING]
    # So on the Maven 4 columns the optional form is strictly better: it keeps
    # the profile where it exists and stops the cell from dying at startup
    # where it does not.
    #
    # Deliberately NOT applied to the Maven 3 columns. 3.9.16 does not know the
    # syntax and looks for a profile literally named "?run-its", warning that
    # it does not exist -- which would silently leave run-its INACTIVE and skip
    # the ITs of every project that does have the profile. Measured too.
    local v_mvn_version
    v_mvn_version=$(variant_version "${variant}")
    if [[ "${v_mvn_version}" == 4* && " ${goals} " == *" -Prun-its "* ]]; then
      goals=${goals//-Prun-its/-P?run-its}
    fi
    mvn_info="variant ${variant} (Maven ${v_mvn_version})"
    [[ -n "${v_javahome}" ]] && mvn_info="${mvn_info}, JDK $(effective_jdk "${project}" "${variant}")"
  elif test -r "${project_dir}/mvnw"; then
    mvn="./mvnw"
    mvn_info="with wrapper"
  else
    mvn=$(select_mvn "${project}" "${project_dir}")
    if [[ "${mvn}" != "mvn" ]]; then
      local detected_version
      detected_version=$(echo "${mvn}" | sed 's|.*/maven/\([^/]*\)/.*|\1|')
      mvn_info="without wrapper (using Maven ${detected_version})"
    else
      mvn_info="without wrapper"
    fi
  fi
  # Decide retry budget. --retry on the CLI (RETRY_CLI) wins and applies
  # to ALL projects; without it, projects listed in FLAKY_PROJECTS get a
  # per-project override (second field in flaky-projects.txt) or
  # FLAKY_RETRY_DEFAULT; all others get 0.
  local is_flaky=false
  for fp in ${FLAKY_PROJECTS:-}; do
    if [[ "${project}" == "${fp}" ]]; then
      is_flaky=true
      break
    fi
  done
  local max_retries=0
  if [[ -n "${RETRY_CLI:-}" ]]; then
    max_retries="${RETRY_CLI}"
  elif ${is_flaky}; then
    max_retries=$(get_flaky_retry_count "${project}")
  fi

  logs="${v_logroot}/${project}/${run_ts:-$(date +%y%m%d-%H%M)}-${task}-$$-${counter}.log"
  echo -n "${project} (${counter}/${noof_projects}), a Maven project ${mvn_info}, build (logs: '${logs}') "
  set +e
  # Per-project timing. Stage totals alone cannot distinguish "slower" from
  # "more projects", and they hide the handful of repositories that dominate a
  # phase. Recorded together with the 1-minute load average, so a slow run on a
  # busy machine can be told apart from a genuine regression.
  local _t0; _t0=$(date +%s)
  local attempt=0
  local current_logs

  # Cell timeout (opt-in via CELL_TIMEOUT; see cell_timeout_for). NOT local --
  # the caller reads it to classify the cell, and a build failure and a
  # timeout must not look alike in the matrix.
  EXEC_MVN_TIMED_OUT=false
  local _to_secs _to_prefix="" _to_bin
  _to_secs=$(cell_timeout_for "${project}")
  if [[ -n "${_to_secs}" && "${_to_secs}" != "0" ]]; then
    if _to_bin=$(timeout_bin); then
      # --kill-after: SIGTERM first so Maven can unwind, SIGKILL if it will not.
      _to_prefix="${_to_bin} --kill-after=60 ${_to_secs}"
    elif [[ -z "${_TIMEOUT_WARNED:-}" ]]; then
      _TIMEOUT_WARNED=1
      echo "WARNING: CELL_TIMEOUT set but no timeout/gtimeout found; cells run unlimited" >&2
    fi
  fi
  while :; do
    if [[ ${attempt} -eq 0 ]]; then
      current_logs="${logs}"
    else
      current_logs="${logs%.log}-retry${attempt}.log"
    fi
    (
      cd "${project_dir}"
      [[ -n "${v_javahome}" ]] && export JAVA_HOME="${v_javahome}"
      [[ -n "${proj_javahome}" ]] && export JAVA_HOME="${proj_javahome}"
      # A cell's JDK must win on PATH too, not only in JAVA_HOME. The
      # jqAssistant baseline near the top of this file runs at FILE level and
      # prepends ${JQA_JDK_HOME}/bin -- JDK 25 by default -- so it leaked into
      # every matrix cell on every column. Maven itself was unaffected (it
      # honours JAVA_HOME), but a tool resolved from PATH ran under the wrong
      # JDK. Measured 2026-10-27 on plugins/core-4/maven-compiler-plugin: it
      # forks the bare name "javac" (AbstractCompilerMojo.DEFAULT_EXECUTABLE),
      # ProcessBuilder found 25.0.4-tem, and the resulting v69
      # module-info.class could not be read back by the JDK 21 Maven JVM --
      # 1 of 84 ITs failing on three columns, for six weeks.
      if [[ -n "${JAVA_HOME:-}" ]]; then
        export PATH="${JAVA_HOME}/bin:${PATH#"${JQA_JDK_HOME:-}/bin:"}"
      fi
      # The CLI override above does not reach a FORKED build. We export the
      # split properties through MAVEN_OPTS, and MAVEN_OPTS is an environment
      # variable: an integration test that spawns its own Maven inherits
      # split=true whatever the outer command line says. So strip the
      # properties for an opted-out project rather than override them.
      #
      # Proven on plugins/packaging/maven-ear-plugin, whose EarMojoIT forks
      # Maven against a flat fixture repository checked into the project
      # (src/test/resources/m2repo). With the properties exported, the fork
      # looked under m2repo/{installed,cached}/... and 101 of 103 tests failed
      # on a missing eartest:ejb-sample-one:jar:1.0; with MAVEN_OPTS cleared,
      # the same five sampled tests passed. Adding split=false to the outer
      # CLI alone did not fix it -- it only moved the breakage to the plugin
      # jar, because invoker:install then wrote flat while the fork still
      # looked under installed/snapshots/.
      if ${split_skip}; then
        strip_lrm_split_opts
      fi
      # shellcheck disable=SC2086
      ${_to_prefix} ${mvn} -B -s "${v_settings}" ${opts} ${goals} 2>&1
    ) > "${current_logs}"
    status="${?}"
    # 124 is timeout's "the command outlived its budget".
    if [[ ${status} -eq 124 && -n "${_to_prefix}" ]]; then
      EXEC_MVN_TIMED_OUT=true
      echo "--- maven-tools: cell exceeded ${_to_secs}s and was terminated ---" >> "${current_logs}"
      break    # no retry: a retry would spend the same budget on the same hang
    fi
    [[ ${status} -eq 0 ]] && break
    [[ ${attempt} -ge ${max_retries} ]] && break
    attempt=$((attempt + 1))
  done
  # The outer Maven's exit code, for callers that must classify the run. NOT
  # local, and not derivable from the log: an IT suite's log carries one
  # BUILD SUCCESS/FAILURE per forked build, so grepping it cannot tell the
  # outer result from a nested one.
  EXEC_MVN_STATUS="${status}"

  local retry_tag=""
  if [[ ${attempt} -eq 1 ]]; then
    retry_tag=" after 1 retry"
  elif [[ ${attempt} -gt 1 ]]; then
    retry_tag=" after ${attempt} retries"
  fi
  local _elapsed=$(( $(date +%s) - _t0 ))
  local _load
  _load=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{print $1}')
  local _timings="${root}/metrics/project-timings.tsv"
  if [[ ! -f "${_timings}" ]]; then
    mkdir -p "${root}/reports"
    printf 'ended_at\ttask\tproject\tseconds\tstatus\tload1\tvariant\n' > "${_timings}"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date '+%F %T')" "${task}" "${project}" "${_elapsed}" \
    "$(if [[ ${status} -eq 0 ]]; then echo ok; elif ${EXEC_MVN_TIMED_OUT}; then echo timeout; else echo failed; fi)" "${_load:-}" "${variant:-}" \
    >> "${_timings}"

  if ${EXEC_MVN_TIMED_OUT}; then
    echo "TIMED OUT after ${_to_secs}s${ext} [${_elapsed}s]"
  elif test ${status} -ne 0; then
    echo "failed${retry_tag}${ext} [${_elapsed}s]"
    test "${PREVIEW_LOGLINES:-0}" -gt 0 && tail -"${PREVIEW_LOGLINES}" "${current_logs}"
    if eval "${FAIL_FAST:-false}"; then
      echo "Failing fast and current execution failed with status '${status}'"
      exit ${status}
    fi
  else
    echo "succeeded${retry_tag}${ext} [${_elapsed}s]"
  fi
  set -e
}
# --- Backup exclusion ------------------------------------------------------
# Keep high-churn, fully reproducible directories out of Time Machine. A 4 GB
# directory written afresh every night is snapshotted hourly, which is what
# turned a two-hour run into twelve and filled the volume from 116 GB free to
# 43 in four days: the cost is the change rate times the snapshot frequency,
# not the net delta.
#
# Done by the producing script rather than left to the tm-exclusions sweep:
# that sweep reports "added=0" for these paths even though its own find
# predicate matches them, and a job must not depend on an external sweep for
# its own throughput. The exclusion is path-based and dies with the directory,
# which is correct -- each run excludes the tree it just created.
#
# Lives here, not in a single caller, because every producer of such a tree
# needs it (the nightly's store, build-maven-lines' worktrees). It carries its
# own timestamp instead of calling a stamp() the caller may not define.
exclude_from_backup() {
  command -v tmutil >/dev/null 2>&1 || return 0
  mkdir -p "$1" 2>/dev/null || return 0
  tmutil addexclusion "$1" 2>/dev/null \
    && echo "[$(date '+%F %T')] excluded from Time Machine: $(basename "$1")" \
    || echo "[$(date '+%F %T')] could not exclude $(basename "$1") from Time Machine" >&2
  return 0
}
