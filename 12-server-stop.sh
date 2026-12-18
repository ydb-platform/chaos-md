#!/usr/bin/env bash
# Совместимость с прежним именем сценария.
exec "${BASH}" "$(dirname "${BASH_SOURCE[0]}")/scenarios/infrastructure/server-stop.sh" "$@"
