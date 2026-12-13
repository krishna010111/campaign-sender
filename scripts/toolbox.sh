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
# Git Bash on Windows rewrites /work into C:/Program Files/Git/work; stop it. No effect elsewhere.
export MSYS_NO_PATHCONV=1

NAME=campaign-toolbox
IMAGE="campaign-toolbox:$(git hash-object tools/Dockerfile | cut -c1-12)"
TTY=(); [[ -t 0 && -t 1 ]] && TTY=(-it)
[[ $# -eq 0 ]] && set -- bash

# Second terminal: join the running container.
if [[ -n "$(docker ps -q --filter "name=^${NAME}$")" ]]; then
  exec docker exec ${TTY[@]+"${TTY[@]}"} "$NAME" "$@"
fi

# A failed start (e.g. port in use) can leave a stopped container holding the name.
docker rm -f "$NAME" >/dev/null 2>&1 || true

# Publish 8080/8081 (for `make forward`) only if they are free on your Mac. Something else on the
# port (often the local java -jar experiments or docker compose) would make docker run fail.
PORT_ARGS=()
# TOOLBOX_NET=host: share the host's network instead of Docker's bridge. Fixes "connection reset
# by peer" on uploads/downloads with Docker Engine inside WSL2. Ports need no publishing then:
# whatever listens in the container listens on the host (and Windows reaches it as localhost).
if [[ "${TOOLBOX_NET:-}" == host ]]; then
  PORT_ARGS=(--network host)
fi
for port in 8080 8081; do
  [[ "${TOOLBOX_NET:-}" == host ]] && break
  # timeout: on some WSL network setups a connect to a closed port hangs instead of being refused.
  if timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then
    echo ">> port $port is busy on your Mac (lsof -nP -iTCP:$port -sTCP:LISTEN); not publishing it."
    echo "   The toolbox still works; only reaching that port from your Mac's browser/curl won't."
  else
    PORT_ARGS+=(-p "127.0.0.1:$port:$port")
  fi
done

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo ">> building $IMAGE (first time: ~3-5 min)"
  docker build -t "$IMAGE" tools
fi

# Credentials come from ONE place: lab.env if it exists, otherwise your Mac shell's exports.
# (Mixing them let stale keys exported in the shell override fresh ones in lab.env.)
ENV_ARGS=(-e "AWS_REGION=${AWS_REGION:-us-east-1}")
if [[ -f lab.env ]]; then
  if grep -qE '^AWS_[A-Z_]+=["'"'"' ]|[ "'"'"']$' lab.env; then
    echo ">> lab.env has quotes or spaces around a value. Docker keeps them as part of the key, so AWS"
    echo "   will reject it. Write KEY=value with nothing else (and LF line endings, not Windows CRLF)."
  fi
  ENV_ARGS+=(--env-file lab.env)
else
  ENV_ARGS+=(-e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN)
fi

mkdir -p .tfcache   # one copy of the AWS provider (~100 MB) shared by every infra/ layer
exec docker run --rm ${TTY[@]+"${TTY[@]}"} --name "$NAME" \
  -v "$PWD":/work -w /work \
  -v campaign-m2:/root/.m2 \
  "${ENV_ARGS[@]}" \
  -e KUBECONFIG=/work/.kube/config \
  -e TF_PLUGIN_CACHE_DIR=/work/.tfcache -e TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE=true \
  -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0=/work \
  -e PF_ADDRESS=0.0.0.0 \
  ${PORT_ARGS[@]+"${PORT_ARGS[@]}"} \
  "$IMAGE" "$@"
