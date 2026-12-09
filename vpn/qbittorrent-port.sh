#!/bin/sh
# Appelé par Gluetun quand le port forwarding est établi.
# $1 = port forwardé, $2 = interface VPN. qBittorrent doit autoriser localhost sans
# authentification (bypass_local_auth), ce que setup.sh active en mode VPN.
wget -O- -nv --retry-connrefused \
  --post-data "json={\"listen_port\":$1,\"current_network_interface\":\"$2\",\"random_port\":false,\"upnp\":false}" \
  "http://127.0.0.1:${QBIT_PORT:-8080}/api/v2/app/setPreferences"
