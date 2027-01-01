# shellcheck shell=bash
# pom-properties.sh - read a <property> from this repo's own pom.xml.
#
# Sourced, never executed. Defines exactly one function and one private
# variable, and has NO side effects: it is meant for scripts that must not
# pull in common-functions.sh, which does a great deal of work at source time
# (PATH sanitising, project lists, Maven discovery, MAVEN_OPTS).
#
# WHY THIS EXISTS
#     The harness pins third-party versions -- the mimir and Develocity build
#     extensions, jQAssistant, its Neo4j container image, the SDKman Maven the
#     jQA stages run on. As bash literals they were invisible to Dependabot
#     and duplicated across scripts: neo4j:5.26.20-community appeared in three
#     files and 3.9.16 in another three, so "bump the version" meant finding
#     every copy. They now live in pom.xml as real coordinates whose version
#     is a property, which Dependabot follows, and are read back here.
#
#     The matching environment variable still wins, so NEO4J_IMAGE=x overrides
#     for a single run exactly as before.
#
#     sed and not Maven: several callers run precisely when Maven is the thing
#     that is broken. The property block is flat, one element per line, so a
#     regex is honest; and every caller passes a fallback, so a missing or
#     malformed pom degrades to the literal that script used before rather
#     than to an empty version string.

# Resolved from this file's own location, so a caller needs no variables of
# its own and it does not matter where it was invoked from.
#
# "CDPATH= cd" and not a bare cd: when CDPATH is set -- and godestorm's login
# profile sets it -- cd PRINTS the directory it resolved, so $(cd .. && pwd)
# captures the path twice and every lookup silently falls back to its literal.
# Measured there 2027-01-01, where this returned the repo root twice over
# while working fine on the other machine. bin/install-maven-dist already
# guards the same way.
_pom_properties_root=$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)

# pom_property <property-name> [fallback]
pom_property() {
  local name="${1}" fallback="${2:-}" v="" esc
  esc=${name//./\\.}
  if [[ -r "${_pom_properties_root}/pom.xml" ]]; then
    v=$(sed -n "s|^[[:space:]]*<${esc}>\([^<]*\)</${esc}>[[:space:]]*$|\1|p" \
          "${_pom_properties_root}/pom.xml" 2>/dev/null | head -1)
  fi
  [[ -n "${v}" ]] || v="${fallback}"
  printf '%s' "${v}"
}
