#!/usr/bin/env bash
# task-docker.sh: sourced library that stops the Docker compose stacks started
# from a dir before the dir is removed, while their compose files still exist.
# Never sets shell options or exits the caller.
#
# Ownership is the compose working_dir label, never a name that looks right.
# A project with any container started outside the dir is left running: a
# fixed `name:` or COMPOSE_PROJECT_NAME shares one project between checkouts.

TASK_DOCKER="${TASK_DOCKER:-docker}"
COMPOSE_PROJECT_LABEL='com.docker.compose.project'
COMPOSE_WORKDIR_LABEL='com.docker.compose.project.working_dir'

# The dir with symlinks resolved; the path itself when it does not exist.
docker_physical_dir() {
  (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
}

# "<project>\t<working-dir>" per compose container; nothing when docker is
# missing or its daemon is not running.
compose_containers() {
  command -v "$TASK_DOCKER" >/dev/null 2>&1 || return 0
  "$TASK_DOCKER" ps -a --filter "label=$COMPOSE_PROJECT_LABEL" \
    --format "{{.Label \"$COMPOSE_PROJECT_LABEL\"}}	{{.Label \"$COMPOSE_WORKDIR_LABEL\"}}" 2>/dev/null </dev/null ||
    true
}

# docker_stop_stacks <dir>: stops the compose projects started from <dir> or
# below it, with their volumes. Prints one line per project it found; a
# project it could not stop does not fail the call.
docker_stop_stacks() {
  local dir project workdir output
  local -A inside=() outside=()
  dir="$(docker_physical_dir "$1")"
  while IFS=$'\t' read -r project workdir; do
    [ -n "$project" ] || continue
    workdir="$(docker_physical_dir "$workdir")"
    if [ "$workdir" = "$dir" ] || [[ "$workdir" == "$dir"/* ]]; then
      inside[$project]=1
    else
      outside[$project]=1
    fi
  done <<<"$(compose_containers)"
  [ "${#inside[@]}" -gt 0 ] || return 0
  while IFS= read -r project; do
    if [ -n "${outside[$project]:-}" ]; then
      printf 'left docker project %s running: it also has containers outside %s\n' "$project" "$dir"
    elif output="$("$TASK_DOCKER" compose -p "$project" down --volumes --remove-orphans 2>&1 </dev/null)"; then
      printf 'stopped docker project %s\n' "$project"
    else
      printf 'could not stop docker project %s: %s\n' "$project" "$(tr '\n' ' ' <<<"$output" | sed 's/ *$//')"
    fi
  done < <(printf '%s\n' "${!inside[@]}" | sort)
}
