#!/usr/bin/env bash
# Совместимость с прежним именем сценария.
exec "${BASH}" "$(dirname "${BASH_SOURCE[0]}")/scenarios/infrastructure/dc-plus-node-kill.sh" "$@"
