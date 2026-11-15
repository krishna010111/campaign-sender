#!/usr/bin/env bash
# Runs a command (or a shell) inside the toolbox container. Docker is the only thing your Mac needs.
#
#   scripts/toolbox.sh                 interactive shell with terraform, aws, kubectl, helm, ansible, mvn ...
#   scripts/toolbox.sh make up         run one command and exit
#
# What lives where:
#   tools                      -> the IMAGE (campaign-toolbox:<hash>); rebuilt only when tools/Dockerfile changes
#   your repo, Terraform state,
#   kubeconfig, logs           -> your Mac (this folder is mounted at /work), so they survive the container
#   Maven downloads            -> a Docker volume (campaign-m2), so builds stay fast
#   the container itself       -> thrown away when the FIRST terminal that started it exits (--rm)
#
# Open more terminals with the same command: they join the running container (docker exec), so
# they share its port-forwards and everything else.
#
# AWS credentials: export AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY in your Mac shell first, or put
# them in ./lab.env (gitignored), one KEY=value per line. New lab = new keys = edit lab.env.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME=campaign-toolbox
IMAGE="campaign-toolbox:$(git hash-object tools/Dockerfile | cut -c1-12)"
TTY=(); [[ -t 0 && -t 1 ]] && TTY=(-it)
[[ $# -eq 0 ]] && set -- bash

# Second terminal: join the running container.
if [[ -n "$(docker ps -q --filter "name=^${NAME}$")" ]]; then
  exec docker exec "${TTY[@]}" "$NAME" "$@"
fi

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo ">> building $IMAGE (first time: ~3-5 min)"
  docker build -t "$IMAGE" tools
fi

ENV_ARGS=(-e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN -e "AWS_REGION=${AWS_REGION:-us-east-1}")
[[ -f lab.env ]] && ENV_ARGS+=(--env-file lab.env)

exec docker run --rm "${TTY[@]}" --name "$NAME" \
  -v "$PWD":/work -w /work \
  -v campaign-m2:/root/.m2 \
  "${ENV_ARGS[@]}" \
  -e KUBECONFIG=/work/.kube/config \
  -e PF_ADDRESS=0.0.0.0 \
  -p 127.0.0.1:8080:8080 -p 127.0.0.1:8081:8081 \
  "$IMAGE" "$@"
