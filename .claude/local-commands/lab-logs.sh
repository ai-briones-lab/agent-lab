#!/usr/bin/env bash
# /lab-logs <project> [agent] [-n N]: what ./lab logs says, without a model call.
exec ./lab logs "$@"
