#!/bin/sh
# Ensure agent rgctl invocations cannot skip the pod policy:
#   discover            -> --with-limits
#   vuln analyze|scan   -> --strict-reachability
# Spec from RGCTL_WITH_LIMITS: max-mem-mb=<N>,threads=<N>
# (aliases: max-mem|memory-mb , thread|max-thread|max-threads).
set -eu

RGCTL_BIN="${RGCTL_BIN:-/usr/local/libexec/rgctl}"
LIMITS_SPEC="${RGCTL_WITH_LIMITS:-max-mem-mb=1536,threads=1}"

is_discover=0
is_vuln_reachability=0
has_with_limits=0
has_strict=0
pos=0
c1=""
c2=""
c3=""
skip_value=0

for arg in "$@"; do
  if [ "$skip_value" -eq 1 ]; then
    skip_value=0
    continue
  fi
  case "$arg" in
    --with-limits|--with-limits=*) has_with_limits=1 ;;
    --strict-reachability) has_strict=1 ;;
  esac

  case "$arg" in
    --strict-reachability|--offline|--with-dep-stubs|--with-cfg|--with-taint|--summary|--with-alias|--full|--write-json-graph|--with-universe|--with-security|--help|--version|-h|-V)
      continue
      ;;
    --*=*)
      continue
      ;;
    -*)
      # Option that takes a value (-f json, --osv file, --with-limits SPEC).
      skip_value=1
      continue
      ;;
  esac
  pos=$((pos + 1))
  case "$pos" in
    1) c1="$arg" ;;
    2) c2="$arg" ;;
    3) c3="$arg" ;;
  esac
done

if [ "$c1" = "discover" ]; then
  is_discover=1
fi
if [ "$c1" = "vuln" ] && { [ "$c2" = "analyze" ] || [ "$c2" = "scan" ]; }; then
  is_vuln_reachability=1
fi
if [ "$c1" = "security" ] && [ "$c2" = "vuln" ] && { [ "$c3" = "analyze" ] || [ "$c3" = "scan" ]; }; then
  is_vuln_reachability=1
fi

export RGCTL_WITH_LIMITS="${LIMITS_SPEC}"

if [ "$is_discover" -eq 1 ] && [ "$has_with_limits" -eq 0 ]; then
  exec "$RGCTL_BIN" "$@" --with-limits "${LIMITS_SPEC}"
fi

if [ "$is_vuln_reachability" -eq 1 ] && [ "$has_strict" -eq 0 ]; then
  exec "$RGCTL_BIN" "$@" --strict-reachability
fi

exec "$RGCTL_BIN" "$@"
