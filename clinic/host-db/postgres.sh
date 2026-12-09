#!/bin/bash
# Run by the com.bahmni.postgres LaunchDaemon: postgres BINARY DATADIR in the foreground.
# launchd's SIGTERM becomes a fast shutdown (SIGINT): a plain SIGTERM waits for every client, the containers included.
"$1" -D "$2" &
pid=$!
trap 'kill -INT "$pid" 2>/dev/null' TERM
wait "$pid"
rc=$?
# A trapped TERM ends the first wait early; wait again for postgres itself.
while kill -0 "$pid" 2>/dev/null; do wait "$pid"; rc=$?; done
exit "$rc"
