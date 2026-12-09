#!/usr/bin/env bash
# Déploiement et configuration automatiques de la stack ARR.
# Lance ./setup.sh --help pour la liste des commandes.
set -Eeuo pipefail

REPO_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
ENV_FILE=$REPO_DIR/.env
VPN_ENV_FILE=$REPO_DIR/vpn/gluetun.env
COMPOSE_BASE=docker-compose.yml
COMPOSE_VPN=docker-compose.yml:docker-compose.vpn.yml
MIN_COMPOSE=2.24 # requis pour « !reset » dans docker-compose.vpn.yml

# --------------------------------------------------------------------------- affichage

if [[ -t 1 ]]; then
  C_B=$'\e[1m' C_G=$'\e[32m' C_Y=$'\e[33m' C_R=$'\e[31m' C_C=$'\e[36m' C_D=$'\e[2m' C_0=$'\e[0m'
else
  C_B='' C_G='' C_Y='' C_R='' C_C='' C_D='' C_0=''
fi
WARNINGS=()
step() { printf '\n%s==> %s%s\n' "$C_B$C_C" "$*" "$C_0"; }
ok() { printf '  %s✔%s %s\n' "$C_G" "$C_0" "$*"; }
info() { printf '  %s•%s %s\n' "$C_D" "$C_0" "$*"; }
warn() {
  printf '  %s⚠ %s%s\n' "$C_Y" "$*" "$C_0" >&2
  WARNINGS+=("$*")
}
die() {
  printf '\n%s✖ %s%s\n' "$C_R" "$*" "$C_0" >&2
  exit 1
}
on_error() {
  local code=$? line=$1
  ((BASH_SUBSHELL == 0)) || return 0 # erreurs dans $(...) : gérées par l'appelant
  die "Erreur inattendue ligne $line (code $code) : $BASH_COMMAND"
}
trap 'on_error $LINENO' ERR

usage() {
  cat <<EOF
${C_B}Usage :${C_0} ./setup.sh [commande] [options]

${C_B}Commandes${C_0}
  install           (défaut) installe, démarre et relie toute la stack
  configure         relance uniquement la liaison automatique des applis
  update            met à jour les images et redémarre la stack
  vpn on|off        active ou désactive le VPN pour qBittorrent
  info              affiche les URLs, identifiants et clés d'API
  status            état des conteneurs
  logs [service]    suit les logs
  down              arrête la stack

${C_B}Options${C_0}
  --vpn / --no-vpn  choisit le mode sans poser la question
  -y, --yes         mode non interactif (valeurs par défaut ou celles du .env)
  -h, --help        affiche cette aide

Toutes les valeurs du .env peuvent être passées en variables d'environnement
au premier lancement, ex. : DATA_ROOT=/srv/media ./setup.sh --no-vpn -y
EOF
}

# --------------------------------------------------------------------------- saisie

ASSUME_YES=0
interactive() { ((!ASSUME_YES)) && [[ -t 0 ]]; }

# ask VAR "question" défaut [secret]
ask() {
  local __var=$1 __q=$2 __def=$3 __secret=${4:-} __ans=''
  if ! interactive; then
    printf -v "$__var" '%s' "$__def"
    return
  fi
  if [[ -n $__secret ]]; then
    read -rsp "  $__q${__def:+ [laisser vide pour garder la valeur actuelle]} : " __ans
    echo
  else
    read -rp "  $__q${__def:+ [$__def]} : " __ans
  fi
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

# confirm "question" [O|N] — renvoie la valeur par défaut en mode non interactif
confirm() {
  local def=${2:-O} ans
  if ! interactive; then
    [[ $def == O ]]
    return
  fi
  read -rp "  $1 $([[ $def == O ]] && echo '[O/n]' || echo '[o/N]') " ans
  [[ ${ans:-$def} =~ ^[oOyY] ]]
}

# --------------------------------------------------------------------------- privilèges / docker

as_root() { if ((EUID == 0)); then "$@"; else sudo "$@"; fi; }

DOCKER=(docker)
dk() { "${DOCKER[@]}" "$@"; }
compose() { dk compose --project-directory "$REPO_DIR" "$@"; }

install_pkgs() {
  if command -v apt-get >/dev/null; then
    as_root apt-get update -qq && as_root apt-get install -y -qq "$@"
  elif command -v dnf >/dev/null; then
    as_root dnf install -y -q "$@"
  elif command -v pacman >/dev/null; then
    as_root pacman -Sy --noconfirm --needed "$@"
  elif command -v apk >/dev/null; then
    as_root apk add --no-cache "$@"
  elif command -v zypper >/dev/null; then
    as_root zypper -n install "$@"
  else
    die "Gestionnaire de paquets inconnu : installe manuellement $*"
  fi
}

version_ge() { [[ $(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1) == "$2" ]]; }

ensure_deps() {
  step "Vérification des dépendances"
  local missing=() c
  for c in curl jq openssl ss; do command -v "$c" >/dev/null || missing+=("$c"); done
  if ((${#missing[@]})); then
    info "Installation de : ${missing[*]}"
    local pkgs=("${missing[@]}")
    pkgs=("${pkgs[@]/#ss/iproute2}")
    install_pkgs "${pkgs[@]}"
  fi

  if ! command -v docker >/dev/null; then
    confirm "Docker n'est pas installé. L'installer avec le script officiel (get.docker.com) ?" O ||
      die "Docker est requis : https://docs.docker.com/engine/install/"
    curl -fsSL https://get.docker.com | as_root sh
    as_root systemctl enable --now docker 2>/dev/null || true
  fi

  if ! docker info >/dev/null 2>&1; then
    if sudo docker info >/dev/null 2>&1; then
      DOCKER=(sudo docker)
      info "Docker est utilisé via sudo (ajoute-toi au groupe docker pour t'en passer)"
    else
      die "Impossible de joindre le démon Docker (est-il démarré ?)"
    fi
  fi

  local v
  v=$(dk compose version --short 2>/dev/null) || {
    info "Installation du plugin docker compose"
    install_pkgs docker-compose-plugin
    v=$(dk compose version --short)
  }
  v=${v#v}
  version_ge "$v" "$MIN_COMPOSE" || die "docker compose $v trop ancien (>= $MIN_COMPOSE requis)"
  ok "Docker $(dk version --format '{{.Server.Version}}'), compose $v"
}

# --------------------------------------------------------------------------- .env

ENV_KEYS=(
  COMPOSE_PROJECT_NAME COMPOSE_FILE PUID PGID TZ CONFIG_ROOT DATA_ROOT
  ARR_USER ARR_PASSWORD MEDIA_LANG MEDIA_COUNTRY SUBTITLE_LANGS
  QBIT_PORT TORRENT_PORT PROWLARR_PORT SONARR_PORT RADARR_PORT LIDARR_PORT
  BAZARR_PORT JELLYFIN_PORT SEERR_PORT HOMARR_PORT
  PROWLARR_API_KEY SONARR_API_KEY RADARR_API_KEY LIDARR_API_KEY HOMARR_SECRET_KEY
  JELLYFIN_API_KEY BAZARR_API_KEY SEERR_API_KEY
)

# Lit le .env sans l'exécuter. Priorité : .env > variable d'environnement > défaut.
load_env() {
  local line k v
  if [[ -f $ENV_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
      k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
      [[ " ${ENV_KEYS[*]} " == *" $k "* ]] || continue
      if [[ $v =~ ^\'(.*)\'$ || $v =~ ^\"(.*)\"$ ]]; then
        v=${BASH_REMATCH[1]}
      else
        v=${v%%[[:space:]]#*}
      fi
      printf -v "$k" '%s' "$v"
    done <"$ENV_FILE"
  fi
  : "${COMPOSE_PROJECT_NAME:=arr}" "${COMPOSE_FILE:=}"
  : "${PUID:=${SUDO_UID:-$(id -u)}}" "${PGID:=${SUDO_GID:-$(id -g)}}"
  : "${TZ:=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo Europe/Paris)}"
  : "${TZ:=Europe/Paris}" "${CONFIG_ROOT:=/opt/arr}" "${DATA_ROOT:=/mnt/data}"
  : "${ARR_USER:=admin}" "${ARR_PASSWORD:=}"
  : "${MEDIA_LANG:=fr}" "${MEDIA_COUNTRY:=FR}" "${SUBTITLE_LANGS:=fr,en}"
  : "${QBIT_PORT:=8080}" "${TORRENT_PORT:=6881}" "${PROWLARR_PORT:=9696}" "${SONARR_PORT:=8989}"
  : "${RADARR_PORT:=7878}" "${LIDARR_PORT:=8686}" "${BAZARR_PORT:=6767}" "${JELLYFIN_PORT:=8096}"
  : "${SEERR_PORT:=5055}" "${HOMARR_PORT:=7575}"
  local key
  for key in PROWLARR_API_KEY SONARR_API_KEY RADARR_API_KEY LIDARR_API_KEY HOMARR_SECRET_KEY \
    JELLYFIN_API_KEY BAZARR_API_KEY SEERR_API_KEY; do
    printf -v "$key" '%s' "${!key-}"
  done
}

save_env() {
  local tmp k v
  tmp=$(mktemp)
  {
    echo "# Généré par setup.sh — modifiable à la main, puis relance ./setup.sh"
    echo "# Contient des mots de passe et clés d'API : ne pas versionner."
    for k in "${ENV_KEYS[@]}"; do
      v=${!k}
      [[ $v =~ [^A-Za-z0-9_./:,+=@-] ]] && v="'$v'"
      echo "$k=$v"
    done
  } >"$tmp"
  install -m 600 "$tmp" "$ENV_FILE"
  rm -f "$tmp"
  [[ -n ${SUDO_UID:-} ]] && chown "$SUDO_UID:$SUDO_GID" "$ENV_FILE"
  return 0
}

gen_key() { openssl rand -hex "${1:-16}"; }
gen_password() { openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20; }

vpn_enabled() { [[ $COMPOSE_FILE == *docker-compose.vpn.yml* ]]; }

# --------------------------------------------------------------------------- VPN (Gluetun)

configure_vpn_env() {
  if [[ -f $VPN_ENV_FILE ]]; then
    if confirm "Garder la configuration VPN existante (vpn/gluetun.env) ?" O; then return; fi
  elif ! interactive; then
    die "vpn/gluetun.env absent : copie vpn/gluetun.env.example vers vpn/gluetun.env et remplis-le, ou relance sans -y"
  fi

  step "Configuration du VPN (Gluetun)"
  info "Fournisseurs supportés : https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers"
  local provider type key addresses user pass countries endpoint_ip endpoint_port pubkey
  ask provider "Fournisseur (protonvpn, mullvad, nordvpn, surfshark, airvpn, private internet access, windscribe, custom…)" protonvpn
  ask type "Protocole (wireguard/openvpn)" wireguard
  local lines=("VPN_SERVICE_PROVIDER=$provider" "VPN_TYPE=$type")

  if [[ $type == wireguard ]]; then
    if [[ $provider == custom ]]; then
      ask endpoint_ip "IP du serveur WireGuard (Endpoint)" ""
      ask endpoint_port "Port du serveur" 51820
      ask pubkey "Clé publique du serveur (PublicKey)" ""
      lines+=("WIREGUARD_ENDPOINT_IP=$endpoint_ip" "WIREGUARD_ENDPOINT_PORT=$endpoint_port" "WIREGUARD_PUBLIC_KEY=$pubkey")
    fi
    ask key "Clé privée WireGuard (PrivateKey de ton fichier .conf)" "" secret
    [[ -n $key ]] || die "La clé privée WireGuard est obligatoire"
    ask addresses "Adresse WireGuard (Address du .conf, ex. 10.2.0.2/32 — vide si non requis)" ""
    lines+=("WIREGUARD_PRIVATE_KEY=$key")
    [[ -n $addresses ]] && lines+=("WIREGUARD_ADDRESSES=$addresses")
  else
    ask user "Identifiant OpenVPN" ""
    ask pass "Mot de passe OpenVPN" "" secret
    lines+=("OPENVPN_USER=$user" "OPENVPN_PASSWORD='$pass'")
  fi

  if [[ $provider != custom ]]; then
    ask countries "Pays des serveurs (vide = tous)" France
    [[ -n $countries ]] && lines+=("SERVER_COUNTRIES=$countries")
  fi

  if confirm "Activer le port forwarding ? (ProtonVPN, PIA, PrivateVPN, PerfectPrivacy uniquement)" N; then
    lines+=("VPN_PORT_FORWARDING=on" "PORT_FORWARD_ONLY=on"
      "VPN_PORT_FORWARDING_UP_COMMAND=/bin/sh /scripts/qbittorrent-port.sh {{PORT}} {{VPN_INTERFACE}}")
  fi

  mkdir -p "$(dirname "$VPN_ENV_FILE")"
  (umask 077 && printf '%s\n' "# Généré par setup.sh" "${lines[@]}" >"$VPN_ENV_FILE")
  [[ -n ${SUDO_UID:-} ]] && chown "$SUDO_UID:$SUDO_GID" "$VPN_ENV_FILE"
  ok "vpn/gluetun.env écrit"
}

# --------------------------------------------------------------------------- étapes d'installation

collect_settings() {
  step "Paramètres"
  local first_run=0
  [[ -f $ENV_FILE ]] || first_run=1

  if ((first_run)); then
    ask CONFIG_ROOT "Dossier des configurations" "$CONFIG_ROOT"
    ask DATA_ROOT "Dossier des données (téléchargements + médias)" "$DATA_ROOT"
    ask TZ "Fuseau horaire" "$TZ"
    ask ARR_USER "Identifiant commun à toutes les applis" "$ARR_USER"
    if [[ -z $ARR_PASSWORD ]] && interactive; then
      read -rsp "  Mot de passe commun [laisser vide pour en générer un] : " ARR_PASSWORD
      echo
    fi
  fi
  [[ -n $ARR_PASSWORD ]] || ARR_PASSWORD=$(gen_password)
  [[ $ARR_PASSWORD != *"'"* ]] || die "Le mot de passe ne doit pas contenir d'apostrophe"

  # Choix du VPN : option > .env existant > question
  case $VPN_CHOICE in
    on) COMPOSE_FILE=$COMPOSE_VPN ;;
    off) COMPOSE_FILE=$COMPOSE_BASE ;;
    *)
      if [[ -z $COMPOSE_FILE ]]; then
        if confirm "Faire passer qBittorrent par un VPN (Gluetun) ?" N; then
          COMPOSE_FILE=$COMPOSE_VPN
        else
          COMPOSE_FILE=$COMPOSE_BASE
        fi
      fi
      ;;
  esac
  vpn_enabled && configure_vpn_env

  local k
  for k in PROWLARR_API_KEY SONARR_API_KEY RADARR_API_KEY LIDARR_API_KEY; do
    [[ -n ${!k} ]] || printf -v "$k" '%s' "$(gen_key 16)"
  done
  [[ -n $HOMARR_SECRET_KEY ]] || HOMARR_SECRET_KEY=$(gen_key 32)

  save_env
  ok "Configuration enregistrée dans .env ($(vpn_enabled && echo 'avec VPN' || echo 'sans VPN'))"
}

# Le port est-il occupé par autre chose que notre stack ?
port_conflict() {
  local port=$1 owner
  [[ -n $(ss -Hltn "sport = :$port" 2>/dev/null) ]] || return 1
  owner=$(dk ps --filter "publish=$port" --format '{{.Names}}' 2>/dev/null | head -1)
  case $owner in
    vpn | qbittorrent | prowlarr | sonarr | radarr | lidarr | bazarr | jellyfin | seerr | homarr) return 1 ;;
  esac
  return 0
}

check_ports() {
  local var changed=0
  for var in QBIT_PORT PROWLARR_PORT SONARR_PORT RADARR_PORT LIDARR_PORT BAZARR_PORT \
    JELLYFIN_PORT SEERR_PORT HOMARR_PORT TORRENT_PORT; do
    while port_conflict "${!var}"; do
      interactive || die "Le port ${!var} ($var) est déjà utilisé : change $var dans .env"
      warn "Le port ${!var} ($var) est déjà utilisé sur cette machine"
      ask "$var" "Autre port pour $var" "$((${!var} + 1))"
      changed=1
    done
  done
  ((changed)) && save_env
  return 0
}

make_dirs() {
  step "Création des dossiers"
  local apps=(prowlarr sonarr radarr lidarr bazarr qbittorrent jellyfin seerr homarr gluetun)
  local dirs=() d
  for d in "${apps[@]}"; do dirs+=("$CONFIG_ROOT/$d"); done
  for d in torrents/tv torrents/movies torrents/music media/tv media/movies media/music; do
    dirs+=("$DATA_ROOT/$d")
  done

  local sudo_needed=0 p
  for d in "$CONFIG_ROOT" "$DATA_ROOT"; do
    p=$d
    while [[ ! -e $p ]]; do p=$(dirname "$p"); done
    [[ -w $p ]] || sudo_needed=1
  done
  [[ $(id -u) == "$PUID" ]] || sudo_needed=1

  local run=()
  ((sudo_needed && EUID != 0)) && run=(sudo)
  "${run[@]}" mkdir -p "${dirs[@]}"
  if ((sudo_needed || EUID == 0)); then
    "${run[@]}" chown "$PUID:$PGID" "$CONFIG_ROOT" "$DATA_ROOT" "$DATA_ROOT"/{torrents,media} "${dirs[@]}"
  fi
  # Seerr tourne avec l'utilisateur « node » (UID 1000) de l'image
  if [[ $(stat -c %u "$CONFIG_ROOT/seerr") != 1000 ]]; then
    as_root chown -R 1000:1000 "$CONFIG_ROOT/seerr"
  fi
  ok "$CONFIG_ROOT (configs) et $DATA_ROOT/{torrents,media}"
}

start_stack() {
  step "Téléchargement des images"
  compose pull --quiet
  step "Démarrage des conteneurs"
  if ! compose up -d --remove-orphans; then
    if vpn_enabled; then
      warn "Derniers logs du VPN :"
      dk logs --tail 25 vpn >&2 || true
      die "Le VPN ne démarre pas : vérifie vpn/gluetun.env puis relance ./setup.sh"
    fi
    die "Échec du démarrage (voir ci-dessus)"
  fi
  ok "Stack démarrée"
}

# --------------------------------------------------------------------------- résumé

host_ip() { hostname -I 2>/dev/null | awk '{print $1}' || echo localhost; }

print_info() {
  local ip
  ip=$(host_ip)
  : "${ip:=localhost}"
  cat <<EOF

${C_B}Applis${C_0}  (identifiant : ${C_B}$ARR_USER${C_0} / mot de passe : ${C_B}$ARR_PASSWORD${C_0})
  Jellyfin     http://$ip:$JELLYFIN_PORT
  Seerr        http://$ip:$SEERR_PORT        (connexion avec le compte Jellyfin)
  Sonarr       http://$ip:$SONARR_PORT
  Radarr       http://$ip:$RADARR_PORT
  Lidarr       http://$ip:$LIDARR_PORT
  Prowlarr     http://$ip:$PROWLARR_PORT
  Bazarr       http://$ip:$BAZARR_PORT
  qBittorrent  http://$ip:$QBIT_PORT  $(vpn_enabled && echo '(via VPN)' || true)
  Homarr       http://$ip:$HOMARR_PORT        (crée ton compte au premier accès)

${C_B}Clés d'API${C_0}  (pour les intégrations Homarr)
  Sonarr    $SONARR_API_KEY
  Radarr    $RADARR_API_KEY
  Lidarr    $LIDARR_API_KEY
  Prowlarr  $PROWLARR_API_KEY
  Bazarr    ${BAZARR_API_KEY:-?}
  Jellyfin  ${JELLYFIN_API_KEY:-?}
  Seerr     ${SEERR_API_KEY:-?}
EOF
}

print_warnings() {
  ((${#WARNINGS[@]})) || return 0
  printf '\n%s%d avertissement(s) :%s\n' "$C_Y" "${#WARNINGS[@]}" "$C_0"
  printf '  - %s\n' "${WARNINGS[@]}"
  echo "  Corrige puis relance : ./setup.sh configure"
}

# --------------------------------------------------------------------------- commandes

require_env() { [[ -f $ENV_FILE ]] || die "Pas de .env : lance d'abord ./setup.sh"; }

# shellcheck source=lib/apps.sh
source "$REPO_DIR/lib/apps.sh"

cmd_install() {
  ensure_deps
  load_env
  collect_settings
  check_ports
  make_dirs
  start_stack
  configure_apps
  save_env
  step "Terminé 🎉"
  print_info
  print_warnings
  echo
  echo "Ajoute tes indexeurs dans Prowlarr : ils seront synchronisés vers Sonarr/Radarr/Lidarr."
}

cmd_configure() {
  require_env
  ensure_deps
  load_env
  configure_apps
  save_env
  print_info
  print_warnings
}

cmd_update() {
  require_env
  ensure_deps
  load_env
  start_stack
  ok "Images à jour (les anciennes se suppriment avec : docker image prune)"
}

cmd_vpn() {
  require_env
  case ${1:-} in
    on) VPN_CHOICE=on ;;
    off) VPN_CHOICE=off ;;
    *) die "Usage : ./setup.sh vpn on|off" ;;
  esac
  ensure_deps
  load_env
  collect_settings
  check_ports
  make_dirs
  start_stack
  configure_apps
  save_env
  print_warnings
}

main() {
  local cmd=install args=()
  VPN_CHOICE=''
  while (($#)); do
    case $1 in
      --vpn) VPN_CHOICE=on ;;
      --no-vpn) VPN_CHOICE=off ;;
      -y | --yes) ASSUME_YES=1 ;;
      -h | --help | help)
        usage
        exit 0
        ;;
      install | configure | update | vpn | info | status | logs | down) cmd=$1 ;;
      *) args+=("$1") ;;
    esac
    shift
  done

  cd "$REPO_DIR"
  case $cmd in
    install) cmd_install ;;
    configure) cmd_configure ;;
    update) cmd_update ;;
    vpn) cmd_vpn "${args[@]}" ;;
    info)
      require_env
      load_env
      print_info
      ;;
    status)
      require_env
      compose ps
      ;;
    logs)
      require_env
      compose logs -f --tail 100 "${args[@]}"
      ;;
    down)
      require_env
      compose down
      ;;
  esac
}

main "$@"
