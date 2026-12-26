#!/usr/bin/env bash
# Use only invocation-owned fixtures on an inert validation daemon.
set -Eeuo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
temporary=$(mktemp -d)
instance="cleanup-test-$(basename "$temporary" | tr '[:upper:]' '[:lower:]')"
prefix=io.randomdevelopment.ci-fleet.
uncertain_volumes=()
cleanup_fixtures() {
  docker ps -aq --filter "label=${prefix}instance=$instance" | xargs -r docker rm -f -v >/dev/null
  docker volume ls -q --filter "label=${prefix}instance=$instance" | xargs -r docker volume rm >/dev/null
  docker network ls -q --filter "label=${prefix}instance=$instance" | xargs -r docker network rm >/dev/null
  if ((${#uncertain_volumes[@]})); then docker volume rm "${uncertain_volumes[@]}" >/dev/null 2>&1 || true; fi
  rm -rf "$temporary"
}
trap cleanup_fixtures EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$temporary/proc/sys/kernel/random" "$temporary/var/run"
cat /proc/sys/kernel/random/boot_id >"$temporary/proc/sys/kernel/random/boot_id"
ln -s /var/run/docker.sock "$temporary/var/run/docker.sock"
labels=(--label "${prefix}managed=true" --label "${prefix}instance=$instance" --label "${prefix}expires-at=1")
image=${CI_FLEET_RUNNER_IMAGE:-ci-fleet-runner:dev}
for outcome in success failure cancellation timeout; do
  network=$(docker network create "${labels[@]}" "$instance-$outcome")
  volume=$(docker volume create "${labels[@]}" "$instance-$outcome")
  # The client can disappear without teardown. The task has its own finite lifetime.
  case "$outcome" in
    success) command='exit 0'; expected=0 ;;
    failure) command='exit 1'; expected=1 ;;
    cancellation) command='exec sleep 30'; expected=137 ;;
    timeout) command='exec timeout 1 sleep 30'; expected=124 ;;
  esac
  container=$(docker create "${labels[@]}" --network "$network" --mount "type=volume,src=$volume,dst=/fixture" --volume /uncertain \
    --entrypoint /bin/bash "$image" -c "$command")
  uncertain=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/uncertain"}}{{.Name}}{{end}}{{end}}' "$container")
  uncertain_volumes+=("$uncertain")
  if [[ "$outcome" == cancellation ]]; then
    docker start --attach "$container" >"$temporary/client.log" 2>&1 &
    client=$!
    for _ in {1..100}; do
      running=$(docker inspect --format '{{.State.Running}}' "$container")
      if [[ "$running" == true ]]; then break; fi
      sleep 0.01
    done
    [[ "$running" == true ]]
    kill -KILL "$client"
    client_status=0
    wait "$client" 2>/dev/null || client_status=$?
    [[ "$client_status" == 137 ]]
    docker kill "$container" >/dev/null
  else
    docker start "$container" >/dev/null
  fi
  status=$(docker wait "$container")
  [[ "$status" == "$expected" ]] || { echo "ERROR $outcome exited $status, expected $expected" >&2; exit 1; }
  CI_FLEET_ROOT_PREFIX="$temporary" "$repo_root/scripts/cleanup.sh" --instance "$instance" >"$temporary/dry-run.log"
  docker inspect "$container" >/dev/null
  CI_FLEET_ROOT_PREFIX="$temporary" "$repo_root/scripts/cleanup.sh" --apply --instance "$instance" >"$temporary/apply.log"
  containers=$(docker ps -aq --filter "id=$container")
  volumes=$(docker volume ls -q --filter "name=^$volume$")
  networks=$(docker network ls -q --filter "id=$network")
  if [[ -n "$containers$volumes$networks" ]]; then
    cat "$temporary/apply.log"
    echo "ERROR host cleanup left $outcome fixture resources" >&2
    exit 1
  fi
  docker volume inspect "$uncertain" >/dev/null
  echo "OK host cleanup after $outcome without project teardown"
done
