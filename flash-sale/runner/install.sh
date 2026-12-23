#!/bin/bash
# Runs once on the runner instance, started by its user data (see bootstrap.sh).
# Installs the tools, checks out the exact commit bootstrap.sh chose, and starts run.sh.
# Everything is logged to /var/log/flash-runner.log, which run.sh publishes with the results.
set -uo pipefail
export HOME=/root
# shellcheck disable=SC1091
source /etc/flash-runner.env
exec >> /var/log/flash-runner.log 2>&1
echo "$(date -u +%H:%M:%S) install.sh: run $RUN_ID, commit ${COMMIT:-branch tip}"

# Versions: the same ones campaign-sender's toolbox used successfully in earlier labs, plus k6 and Maven.
TERRAFORM=1.17.2
KUBECTL=v1.36.6
HELM=v3.22.1
K6=v2.3.0
MAVEN=3.9.16
PROMETHEUS=3.13.7          # LTS
GRAFANA_URL=https://dl.grafana.com/grafana/release/13.2.4/grafana_13.2.4_38252365904_linux_amd64.tar.gz

retry() { for i in 1 2 3; do "$@" && return 0; sleep $(( i * 5 )); done; return 1; }

retry dnf install -y -q git jq python3 tar gzip unzip java-21-amazon-corretto-devel
for p in postgresql17 postgresql16 postgresql15; do dnf install -y -q "$p" && break; done

cd /tmp || exit 1
retry curl -fsSL "https://releases.hashicorp.com/terraform/${TERRAFORM}/terraform_${TERRAFORM}_linux_amd64.zip" -o tf.zip \
  && unzip -o -q tf.zip terraform -d /usr/local/bin
retry curl -fsSL "https://dl.k8s.io/release/${KUBECTL}/bin/linux/amd64/kubectl" -o /usr/local/bin/kubectl \
  && chmod +x /usr/local/bin/kubectl
retry curl -fsSL "https://get.helm.sh/helm-${HELM}-linux-amd64.tar.gz" -o helm.tgz \
  && tar xzf helm.tgz && mv linux-amd64/helm /usr/local/bin/helm
retry curl -fsSL "https://github.com/grafana/k6/releases/download/${K6}/k6-${K6}-linux-amd64.tar.gz" -o k6.tgz \
  && tar xzf k6.tgz && mv "k6-${K6}-linux-amd64/k6" /usr/local/bin/k6
retry curl -fsSL "https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/${MAVEN}/apache-maven-${MAVEN}-bin.tar.gz" -o mvn.tgz \
  && tar xzf mvn.tgz -C /opt && ln -sf "/opt/apache-maven-${MAVEN}/bin/mvn" /usr/local/bin/mvn

# Live dashboard (optional: the lab runs without it)
retry curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS}/prometheus-${PROMETHEUS}.linux-amd64.tar.gz" -o prom.tgz \
  && tar xzf prom.tgz && mv "prometheus-${PROMETHEUS}.linux-amd64/prometheus" /usr/local/bin/prometheus
retry curl -fsSL "$GRAFANA_URL" -o grafana.tgz && tar xzf grafana.tgz -C /opt

for t in terraform kubectl helm k6 mvn psql java jq git aws python3 prometheus; do
  command -v "$t" >/dev/null && echo "ok      $t" || echo "MISSING $t"
done
ls -d /opt/grafana* >/dev/null 2>&1 && echo "ok      grafana" || echo "MISSING grafana"

rm -rf /opt/lab && mkdir -p /opt/lab && cd /opt/lab || exit 1
git init -q && git remote add origin "https://github.com/${REPO}.git"
if [[ -n "${COMMIT:-}" ]] && retry git fetch -q --depth 1 origin "$COMMIT"; then
  git checkout -q FETCH_HEAD
else
  retry git fetch -q --depth 1 origin "$BRANCH" && git checkout -q FETCH_HEAD
fi
echo "$(date -u +%H:%M:%S) install.sh: code at $(git rev-parse --short HEAD), starting run.sh"
cd /opt/lab/flash-sale && exec bash runner/run.sh
