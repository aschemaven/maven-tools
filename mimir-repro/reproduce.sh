#!/usr/bin/env bash
#
# Reproduce the Mimir "Failed to start daemon in time PT1M" failure that hits
# every forked Maven integration test running with a sandboxed user home.
# See README.adoc next to this script.
#
# Usage:
#   ./reproduce.sh [-v VERSION] [-m MVN] [-j JAVA_HOME] [-w WORKDIR] [-f] [-- <extra mvn args>]
#
#   -v VERSION    Mimir extension3 version (default 0.12.0)
#   -m MVN        mvn executable (default: mvn from PATH)
#   -j JAVA_HOME  JDK to build with
#   -w WORKDIR    working directory; MUST be short, see NOTE below (default: mktemp -d)
#   -f            apply the candidate fix -Dmimir.daemon.passOnBasedir=true;
#                 the build is then expected to SUCCEED in a few seconds
#
# NOTE on WORKDIR length: Mimir's daemon listens on a unix domain socket at
# <userhome>/.mimir/mimir-socket, and sockaddr_un caps the path at 104 bytes on
# macOS. With -f the daemon actually binds inside WORKDIR, so a long WORKDIR
# makes the run fail for that unrelated reason. Keep WORKDIR under ~60 bytes.
#
# Exit code 0  = the script observed what it expected (failure without -f,
#                success with -f).
# Exit code 9  = unexpected outcome; inspect the build log it names.

set -u

MIMIR_VERSION="0.12.0"
MVN="${MVN:-mvn}"
JAVA_HOME_ARG="${JAVA_HOME:-}"
WORKDIR=""
FIX="false"
EXTRA=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v) MIMIR_VERSION="$2"; shift 2 ;;
    -m) MVN="$2"; shift 2 ;;
    -j) JAVA_HOME_ARG="$2"; shift 2 ;;
    -w) WORKDIR="$2"; shift 2 ;;
    -f) FIX="true"; shift ;;
    --) shift; EXTRA=("$@"); break ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -z "${WORKDIR}" ]] && WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/mimir-repro.XXXXXX")"
mkdir -p "${WORKDIR}"
PROJECT="${WORKDIR}/project"
USERHOME="${WORKDIR}/userhome"
LOG="${WORKDIR}/build.log"

rm -rf "${PROJECT}" "${USERHOME}"
mkdir -p "${PROJECT}/.mvn" "${USERHOME}"

cat > "${PROJECT}/pom.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>repro</groupId>
  <artifactId>mimir-repro</artifactId>
  <version>1.0</version>
  <packaging>pom</packaging>
</project>
EOF

# This is what maven-tools drops into every component root, and what a forked
# IT picks up by walking UP from its own start directory.
cat > "${PROJECT}/.mvn/extensions.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<extensions>
  <extension>
    <groupId>eu.maveniverse.maven.mimir</groupId>
    <artifactId>extension3</artifactId>
    <version>${MIMIR_VERSION}</version>
  </extension>
</extensions>
EOF

[[ "${FIX}" == "true" ]] && EXTRA+=("-Dmimir.daemon.passOnBasedir=true")

echo "workdir      : ${WORKDIR}"
echo "mimir        : ${MIMIR_VERSION}"
echo "sandbox HOME : ${USERHOME}"
echo "real HOME    : ${HOME}"
echo "candidate fix: ${FIX}"
echo "extra args   : ${EXTRA[*]:-<none>}"
echo

socket="${USERHOME}/.mimir/mimir-socket"
if [[ ${#socket} -ge 104 ]]; then
  echo "WARNING: ${#socket} byte socket path exceeds the 104 byte sockaddr_un limit;"
  echo "         pick a shorter -w WORKDIR or the result will be meaningless."
  echo
fi

# -Duser.home is passed as a JVM argument, exactly as Maven's own
# org.apache.maven.it.Verifier does when it forks Maven for a core IT.
export MAVEN_OPTS="-Duser.home=${USERHOME}"
[[ -n "${JAVA_HOME_ARG}" ]] && export JAVA_HOME="${JAVA_HOME_ARG}"

start=${SECONDS}
( cd "${PROJECT}" && "${MVN}" -B validate ${EXTRA[@]+"${EXTRA[@]}"} ) > "${LOG}" 2>&1
rc=$?
elapsed=$(( SECONDS - start ))

echo "exit code    : ${rc}"
echo "elapsed      : ${elapsed}s"
echo "build log    : ${LOG}"
echo
echo "--- what the Maven-side client waited for --------------------------"
grep -E "Error enabling Mimir|Failed to start daemon|Mimir .* session created" "${LOG}" | head -3
echo
echo "--- which basedir the spawned daemon actually used -----------------"
grep -E "Mimir Daemon .* started|^ *Basedir:|^ *Socket:|Failed to gain exclusive access" "${LOG}" | head -4
echo
echo "--- sandbox .mimir afterwards --------------------------------------"
ls -l "${USERHOME}/.mimir/" 2>/dev/null || echo "(no ${USERHOME}/.mimir)"
echo

if [[ "${FIX}" == "true" ]]; then
  if [[ ${rc} -eq 0 ]]; then
    echo "RESULT: as expected -- with passOnBasedir=true the build SUCCEEDED in ${elapsed}s."
    exit 0
  fi
  echo "RESULT: UNEXPECTED -- the fix run failed (exit ${rc}); see ${LOG}."
  exit 9
fi

if [[ ${rc} -ne 0 ]] && grep -q "Failed to start daemon in time" "${LOG}"; then
  echo "RESULT: reproduced -- the build failed after ${elapsed}s on the daemon timeout."
  exit 0
fi
echo "RESULT: NOT reproduced -- build exit code ${rc}; see ${LOG}."
exit 9
