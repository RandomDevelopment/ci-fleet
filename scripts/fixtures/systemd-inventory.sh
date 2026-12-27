#!/usr/bin/env bash
if [[ $1 == list-unit-files || $1 == list-units ]]; then
  case "$1" in
    list-unit-files)
      printf '%s\n' "${FAKE_SYSTEMD_UNIT_FILES:-}"
      [[ ${FAKE_SYSTEMD_UNIT_FILES_EXIT:-0} == 0 ]] || { printf 'inventory inspection failed\n' >&2; exit "$FAKE_SYSTEMD_UNIT_FILES_EXIT"; }
      ;;
    list-units)
      printf '%s\n' "${FAKE_SYSTEMD_LOADED_UNITS:-}"
      [[ ${FAKE_SYSTEMD_LOADED_UNITS_EXIT:-0} == 0 ]] || { printf 'inventory inspection failed\n' >&2; exit "$FAKE_SYSTEMD_LOADED_UNITS_EXIT"; }
      ;;
  esac
  if [[ -n ${FAKE_ISOLATED_INVENTORY_ERROR:-} ]]; then printf 'inventory inspection failed\n' >&2; exit "$FAKE_ISOLATED_INVENTORY_ERROR"; fi
  if [[ ${FAKE_ISOLATED_INVENTORY_EMPTY:-0} == 1 ]]; then [[ $1 != list-unit-files ]] || exit 1; exit 0; fi
  printf 'ci-fleet-health.service static\nci-fleet-status-receiver.service static\n'
  if [[ -n ${FAKE_ISOLATED_UNIT:-} && ${FAKE_ISOLATED_UNIT_KIND:-$1} == "$1" ]]; then printf '%s static\n' "$FAKE_ISOLATED_UNIT"; fi
  exit 0
fi
