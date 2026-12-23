#!/bin/bash
# Starts Prometheus (:9090) and Grafana (:3000) on the runner. Non-fatal: if either is missing,
# the lab still runs; only the live dashboard is lost.
#   Prometheus scrapes the collector's live endpoint (:9500) and receives k6's metrics by remote write.
#   Grafana: anonymous read-only access, the flash-sale dashboard as home page.
# Port 3000 is open only to LAPTOP_IP (bootstrap.sh adds that rule to the runner's security group).
set -uo pipefail
LAB_DIR=$(cd "$(dirname "$0")/.." && pwd)
M=/opt/monitoring
mkdir -p $M/prom-data $M/grafana-data $M/provisioning/datasources $M/provisioning/dashboards $M/dashboards

if command -v prometheus >/dev/null; then
  cp "$LAB_DIR/monitoring/prometheus.yml" $M/prometheus.yml
  nohup prometheus --config.file=$M/prometheus.yml --storage.tsdb.path=$M/prom-data \
    --web.enable-remote-write-receiver --web.listen-address=0.0.0.0:9090 --storage.tsdb.retention.time=1d \
    > $M/prometheus.log 2>&1 &
  echo "prometheus started"
else
  echo "prometheus not installed: no live dashboard"
fi

GRAFANA_HOME=$(ls -d /opt/grafana* 2>/dev/null | head -1)
if [[ -n "$GRAFANA_HOME" && -x "$GRAFANA_HOME/bin/grafana" ]]; then
  cp "$LAB_DIR/monitoring/grafana/datasources/prometheus.yml" $M/provisioning/datasources/
  sed "s#__DASHBOARDS__#$M/dashboards#" "$LAB_DIR/monitoring/grafana/dashboards/provider.yml" > $M/provisioning/dashboards/provider.yml
  cp "$LAB_DIR/monitoring/grafana/dashboards/flash-sale.json" $M/dashboards/
  (
    cd "$GRAFANA_HOME" || exit 1
    GF_PATHS_DATA=$M/grafana-data GF_PATHS_LOGS=$M GF_PATHS_PROVISIONING=$M/provisioning \
    GF_SERVER_HTTP_PORT=3000 GF_AUTH_ANONYMOUS_ENABLED=true GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer \
    GF_AUTH_DISABLE_LOGIN_FORM=true GF_SECURITY_ADMIN_PASSWORD="$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)" \
    GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=$M/dashboards/flash-sale.json GF_ANALYTICS_REPORTING_ENABLED=false \
    GF_ANALYTICS_CHECK_FOR_UPDATES=false GF_NEWS_NEWS_FEED_ENABLED=false \
      nohup bin/grafana server > $M/grafana.log 2>&1 &
  )
  echo "grafana started"
else
  echo "grafana not installed: no live dashboard"
fi
