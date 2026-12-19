#!/bin/sh

SUPERVISOR_PID=$1
ENGINE_PID=$2

while kill -0 "$SUPERVISOR_PID" 2>/dev/null && kill -0 "$ENGINE_PID" 2>/dev/null; do
    sleep 0.2
done

# The supervisor owns PF rules, token and readiness. It will clean up on
# termination; manipulating those shared paths here could clear a newer run.
if kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
    kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
fi
