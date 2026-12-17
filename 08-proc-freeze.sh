#!/usr/bin/env bash
# Совместимость с прежним именем сценария.
exec "${BASH}" "$(dirname "${BASH_SOURCE[0]}")/scenarios/process/proc-freeze.sh" "$@"
