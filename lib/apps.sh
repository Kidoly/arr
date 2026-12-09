# shellcheck shell=bash
# Liaison automatique des applis via leurs API. Sourcé par setup.sh.
# Chaque étape est idempotente : relancer ./setup.sh configure ne crée pas de doublons.
# Les applis se joignent entre elles par leur nom de service (sonarr:8989, qbittorrent…),
# le script les joint depuis l'hôte via localhost et les ports du .env.

declare -A ARR_VER=([sonarr]=v3 [radarr]=v3 [lidarr]=v1 [prowlarr]=v1)
declare -A ARR_INTERNAL_PORT=([sonarr]=8989 [radarr]=7878 [lidarr]=8686 [prowlarr]=9696)
declare -A ARR_READY=()
QB_READY=''

# --------------------------------------------------------------------------- HTTP

# http METHOD URL [args curl…] : affiche le corps ; échoue si injoignable ou code >= 400
http() {
  local method=$1 url=$2 out code
  shift 2
  out=$(curl -sS -m 60 -X "$method" -w '\n%{http_code}' "$@" "$url" 2>&1) || {
    printf '%s' "$out"
    return 1
  }
  code=${out##*$'\n'}
  printf '%s' "${out%$'\n'*}"
  [[ $code == [23]* ]]
}

# Extrait un message lisible d'une réponse d'erreur JSON (ou brute)
api_error() {
  jq -r 'if type == "array" then map(.errorMessage // .message // tostring) | join(" ; ")
         elif type == "object" then (.message // .error // .errorMessage // tostring)
         else tostring end' <<<"$1" 2>/dev/null || printf '%s' "${1:0:300}"
}

urlencode() { jq -rn --arg s "$1" '$s | @uri'; }

# wait_for <nom> <url> [timeout_s] : attend une réponse 2xx/3xx
wait_for() {
  local name=$1 url=$2 timeout=${3:-240} start=$SECONDS
  until [[ $(curl -s -o /dev/null -m 5 -w '%{http_code}' "$url" || true) == [23]* ]]; do
    if ((SECONDS - start > timeout)); then
      warn "$name ne répond pas ($url) après ${timeout}s"
      return 1
    fi
    sleep 3
  done
}

# --------------------------------------------------------------------------- *arr (Sonarr, Radarr, Lidarr, Prowlarr)

arr_port() { local v=${1^^}_PORT; printf '%s' "${!v}"; }
arr_key() { local v=${1^^}_API_KEY; printf '%s' "${!v}"; }
arr_url() { printf 'http://%s:%s' "$1" "${ARR_INTERNAL_PORT[$1]}"; } # URL vue depuis les conteneurs

# arr <appli> METHOD <chemin sous /api/vX> [json]
arr() {
  local app=$1 method=$2 path=$3 data=${4:-}
  local args=(-H "X-Api-Key: $(arr_key "$app")" -H 'Content-Type: application/json')
  [[ -n $data ]] && args+=(--data "$data")
  http "$method" "http://localhost:$(arr_port "$app")/api/${ARR_VER[$app]}$path" "${args[@]}"
}

arr_wait() {
  local app=$1 out
  wait_for "${app^}" "http://localhost:$(arr_port "$app")/ping" || return 0
  if out=$(arr "$app" GET /system/status); then
    ARR_READY[$app]=1
    ok "${app^} $(jq -r .version <<<"$out")"
  else
    warn "${app^} : l'API refuse la clé du .env ($(api_error "$out"))"
  fi
}

# arr_add <appli> <ressource> <implémentation> <nom> <champs-json> [extra-json] [suffixe-POST]
# Crée l'élément à partir du schéma de l'API, sauf si cette implémentation existe déjà.
arr_add() {
  local app=$1 res=$2 impl=$3 name=$4 fields=$5 extra=${6:-'{}'} suffix=${7:-} list schema body out
  list=$(arr "$app" GET "/$res") || {
    warn "${app^} → $name : lecture impossible ($(api_error "$list"))"
    return 0
  }
  if jq -e --arg i "$impl" 'any(.[]; .implementation == $i)' <<<"$list" >/dev/null; then
    info "${app^} → $name : déjà configuré"
    return 0
  fi
  schema=$(arr "$app" GET "/$res/schema") || {
    warn "${app^} → $name : schéma introuvable"
    return 0
  }
  body=$(jq --arg i "$impl" --arg n "$name" --arg res "$res" --argjson f "$fields" --argjson x "$extra" '
    first(.[] | select(.implementation == $i))
    | .name = $n
    | if has("enable") then .enable = true else . end
    | .fields |= map(if $f[.name] != null then .value = $f[.name] else . end)
    # Notifications : active les événements supportés (sauf grab, santé, mises à jour)
    | if $res == "notification" then
        . as $o
        | reduce (keys[] | select(test("^on[A-Z]"))
                  | select(test("^on(Grab|Health|ApplicationUpdate|ManualInteraction)") | not)) as $k
            (.; .[$k] = ($o["supports" + ($k[0:1] | ascii_upcase) + $k[1:]] // false))
      else . end
    | . * $x' <<<"$schema" 2>/dev/null || true)
  if [[ -z $body ]]; then
    warn "${app^} → $name : implémentation $impl introuvable"
  elif out=$(arr "$app" POST "/$res$suffix" "$body"); then
    ok "${app^} → $name"
  else
    warn "${app^} → $name : $(api_error "$out")"
  fi
}

arr_auth() {
  local app=$1 cfg body out
  cfg=$(arr "$app" GET /config/host) || {
    warn "${app^} : lecture de la config impossible"
    return 0
  }
  body=$(jq --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" '
    .authenticationMethod = "forms" | .authenticationRequired = "enabled"
    | .username = $u | .password = $p | .passwordConfirmation = $p' <<<"$cfg" 2>/dev/null) || {
    warn "${app^} : réponse inattendue de /config/host"
    return 0
  }
  if out=$(arr "$app" PUT "/config/host/$(jq -r .id <<<"$cfg")" "$body"); then
    ok "${app^} : connexion par formulaire ($ARR_USER)"
  else
    warn "${app^} : authentification non configurée ($(api_error "$out"))"
  fi
}

arr_root_folder() {
  local app=$1 path=$2 list body out qp mp
  list=$(arr "$app" GET /rootfolder) || return 0
  if jq -e --arg p "$path" 'any(.[]; (.path | rtrimstr("/")) == $p)' <<<"$list" >/dev/null; then
    info "${app^} → dossier racine $path : déjà présent"
    return 0
  fi
  body=$(jq -nc --arg p "$path" '{path: $p}')
  if [[ $app == lidarr ]]; then
    qp=$(arr lidarr GET /qualityprofile | jq '([.[] | select(.name == "Standard")][0] // .[0]).id' || echo 1)
    mp=$(arr lidarr GET /metadataprofile | jq '([.[] | select(.name == "Standard")][0] // .[0]).id' || echo 1)
    body=$(jq -nc --arg p "$path" --argjson q "$qp" --argjson m "$mp" '{
      name: "Musique", path: $p, defaultQualityProfileId: $q, defaultMetadataProfileId: $m,
      defaultMonitorOption: "all", defaultNewItemMonitorOption: "all", defaultTags: []}')
  fi
  if out=$(arr "$app" POST /rootfolder "$body"); then
    ok "${app^} → dossier racine $path"
  else
    warn "${app^} → dossier racine $path : $(api_error "$out")"
  fi
}

# Champs du client qBittorrent ; seuls ceux présents dans le schéma de l'appli sont utilisés
qbit_fields() {
  jq -nc --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" --arg c "$1" --argjson port "$QBIT_PORT" '{
    host: "qbittorrent", port: $port, useSsl: false, username: $u, password: $p,
    tvCategory: $c, movieCategory: $c, musicCategory: $c, category: $c}'
}

# --------------------------------------------------------------------------- qBittorrent

QB_COOKIE=''

# Succès : « Ok. » (anciennes versions de qBittorrent) ou 204 sans corps (5.x récentes)
qb_login() {
  local out
  out=$(curl -sS -m 10 -c "$QB_COOKIE" -w '\n%{http_code}' --data-urlencode "username=$1" \
    --data-urlencode "password=$2" "http://localhost:$QBIT_PORT/api/v2/auth/login" 2>/dev/null) || return 1
  [[ $out == $'Ok.\n200' || $out == *$'\n204' ]]
}

qb() {
  local path=$1
  shift
  http POST "http://localhost:$QBIT_PORT/api/v2$path" -b "$QB_COOKIE" "$@"
}

configure_qbittorrent() {
  step "qBittorrent"
  wait_for qBittorrent "http://localhost:$QBIT_PORT/" 300 || return 0
  QB_COOKIE=$(mktemp)

  if qb_login "$ARR_USER" "$ARR_PASSWORD"; then
    info "Déjà configuré, mise à jour des préférences"
  else
    # Premier démarrage : qBittorrent affiche un mot de passe temporaire dans ses logs
    local temp
    temp=$(dk logs qbittorrent 2>&1 |
      sed -n 's/.*temporary password is provided for this session: *\([^ ]*\).*/\1/p' | tail -1)
    if [[ -z $temp ]] || ! qb_login admin "$temp"; then
      warn "qBittorrent : connexion impossible (ni identifiants du .env, ni mot de passe temporaire)"
      rm -f "$QB_COOKIE"
      return 0
    fi
  fi

  local prefs out bypass=false
  # En mode VPN, Gluetun met à jour le port forwardé via localhost (vpn/qbittorrent-port.sh)
  vpn_enabled && bypass=true
  prefs=$(jq -nc --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" --argjson b "$bypass" '{
    web_ui_username: $u, web_ui_password: $p, bypass_local_auth: $b,
    save_path: "/data/torrents", temp_path_enabled: false,
    auto_tmm_enabled: true, torrent_changed_tmm_enabled: true,
    save_path_changed_tmm_enabled: true, category_changed_tmm_enabled: true}')
  if out=$(qb /app/setPreferences --data-urlencode "json=$prefs"); then
    ok "Identifiants $ARR_USER, téléchargements dans /data/torrents"
  else
    warn "qBittorrent : préférences non appliquées ($out)"
  fi

  QB_READY=1
  local cat
  for cat in tv movies music; do
    qb /torrents/createCategory --data-urlencode "category=$cat" --data-urlencode "savePath=/data/torrents/$cat" >/dev/null ||
      qb /torrents/editCategory --data-urlencode "category=$cat" --data-urlencode "savePath=/data/torrents/$cat" >/dev/null ||
      warn "qBittorrent : catégorie $cat non créée"
  done
  ok "Catégories tv, movies, music"
  rm -f "$QB_COOKIE"
}

# --------------------------------------------------------------------------- Prowlarr

configure_prowlarr() {
  step "Prowlarr"
  [[ -n ${ARR_READY[prowlarr]:-} ]] || return 0
  arr_auth prowlarr

  local tags tag_id app
  tags=$(arr prowlarr GET /tag) || tags='[]'
  tag_id=$(jq '[.[] | select(.label == "flaresolverr")][0].id // empty' <<<"$tags")
  [[ -n $tag_id ]] || tag_id=$(arr prowlarr POST /tag '{"label":"flaresolverr"}' | jq '.id // empty' || true)
  arr_add prowlarr indexerproxy FlareSolverr FlareSolverr \
    '{"host":"http://flaresolverr:8191/","requestTimeout":60}' "{\"tags\":[${tag_id}]}"
  info "Ajoute le tag « flaresolverr » aux indexeurs protégés par Cloudflare"

  for app in sonarr radarr lidarr; do
    [[ -n ${ARR_READY[$app]:-} ]] || continue
    arr_add prowlarr applications "${app^}" "${app^}" \
      "$(jq -nc --arg u "$(arr_url "$app")" --arg k "$(arr_key "$app")" \
        '{prowlarrUrl: "http://prowlarr:9696", baseUrl: $u, apiKey: $k}')" \
      '{"syncLevel":"fullSync"}'
  done
  [[ -n $QB_READY ]] && arr_add prowlarr downloadclient QBittorrent qBittorrent "$(qbit_fields prowlarr)"
  return 0
}

# --------------------------------------------------------------------------- Jellyfin

JF_TOKEN=''

jf() {
  local method=$1 path=$2 data=${3:-}
  local auth='MediaBrowser Client="arr-setup", Device="setup.sh", DeviceId="arr-setup-sh", Version="1.0"'
  [[ -n $JF_TOKEN ]] && auth+=", Token=\"$JF_TOKEN\""
  local args=(-H "Authorization: $auth" -H 'Content-Type: application/json')
  [[ -n $data ]] && args+=(--data "$data")
  http "$method" "http://localhost:$JELLYFIN_PORT$path" "${args[@]}"
}

configure_jellyfin() {
  step "Jellyfin"
  wait_for Jellyfin "http://localhost:$JELLYFIN_PORT/health" || return 0
  local pub out
  pub=$(jf GET /System/Info/Public) || {
    warn "Jellyfin : API injoignable"
    return 0
  }

  if [[ $(jq -r .StartupWizardCompleted <<<"$pub") != true ]]; then
    if jf POST /Startup/Configuration "$(jq -nc --arg l "$MEDIA_LANG" --arg c "$MEDIA_COUNTRY" \
      '{UICulture: $l, MetadataCountryCode: $c, PreferredMetadataLanguage: $l}')" >/dev/null &&
      jf GET /Startup/User >/dev/null &&
      jf POST /Startup/User "$(jq -nc --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" '{Name: $u, Password: $p}')" >/dev/null &&
      jf POST /Startup/RemoteAccess '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null &&
      jf POST /Startup/Complete >/dev/null; then
      ok "Assistant de démarrage terminé (admin : $ARR_USER)"
    else
      warn "Jellyfin : échec de l'assistant de démarrage"
      return 0
    fi
  fi

  if ! out=$(jf POST /Users/AuthenticateByName "$(jq -nc --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" '{Username: $u, Pw: $p}')"); then
    warn "Jellyfin : connexion impossible avec $ARR_USER (mot de passe changé ?)"
    return 0
  fi
  JF_TOKEN=$(jq -r '.AccessToken // empty' <<<"$out" 2>/dev/null || true)

  local folders spec name type path opts
  folders=$(jf GET /Library/VirtualFolders) || folders='[]'
  opts=$(jq -nc --arg l "$MEDIA_LANG" --arg c "$MEDIA_COUNTRY" \
    '{LibraryOptions: {PreferredMetadataLanguage: $l, MetadataCountryCode: $c}}')
  for spec in "Films|movies|/data/media/movies" "Séries|tvshows|/data/media/tv" "Musique|music|/data/media/music"; do
    IFS='|' read -r name type path <<<"$spec"
    if jq -e --arg p "$path" 'any(.[]; any(.Locations[]; . == $p))' <<<"$folders" >/dev/null; then
      info "Bibliothèque $name : déjà présente"
      continue
    fi
    if out=$(jf POST "/Library/VirtualFolders?name=$(urlencode "$name")&collectionType=$type&paths=$(urlencode "$path")&refreshLibrary=true" "$opts"); then
      ok "Bibliothèque $name ($path)"
    else
      warn "Jellyfin : bibliothèque $name non créée ($(api_error "$out"))"
    fi
  done

  local keys
  keys=$(jf GET /Auth/Keys) || keys='{"Items":[]}'
  JELLYFIN_API_KEY=$(jq -r '[.Items[] | select(.AppName == "Arr")][0].AccessToken // empty' <<<"$keys")
  if [[ -z $JELLYFIN_API_KEY ]]; then
    jf POST "/Auth/Keys?app=Arr" >/dev/null || true
    keys=$(jf GET /Auth/Keys) || keys='{"Items":[]}'
    JELLYFIN_API_KEY=$(jq -r '[.Items[] | select(.AppName == "Arr")][0].AccessToken // empty' <<<"$keys")
  fi
  if [[ -n $JELLYFIN_API_KEY ]]; then ok "Clé d'API « Arr »"; else warn "Jellyfin : clé d'API non créée"; fi
}

# --------------------------------------------------------------------------- Bazarr

bz() {
  local method=$1 path=$2
  shift 2
  http "$method" "http://localhost:$BAZARR_PORT/api$path" -H "X-API-KEY: $BAZARR_API_KEY" "$@"
}

configure_bazarr() {
  step "Bazarr"
  wait_for Bazarr "http://localhost:$BAZARR_PORT/" || return 0
  BAZARR_API_KEY=$(dk exec bazarr cat /config/config/config.yaml 2>/dev/null |
    awk '/^auth:/ {f=1; next} f && /^[^ ]/ {f=0} f && $1 == "apikey:" {print $2}' | tr -d "'\"" || true)
  if [[ -z $BAZARR_API_KEY ]]; then
    warn "Bazarr : clé d'API introuvable dans config.yaml"
    return 0
  fi

  local form=(
    --data-urlencode "settings-auth-type=form"
    --data-urlencode "settings-auth-username=$ARR_USER"
    --data-urlencode "settings-auth-password=$ARR_PASSWORD"
  )
  local app
  for app in sonarr radarr; do
    [[ -n ${ARR_READY[$app]:-} ]] || continue
    form+=(
      --data-urlencode "settings-general-use_$app=true"
      --data-urlencode "settings-$app-ip=$app"
      --data-urlencode "settings-$app-port=${ARR_INTERNAL_PORT[$app]}"
      --data-urlencode "settings-$app-base_url=/"
      --data-urlencode "settings-$app-ssl=false"
      --data-urlencode "settings-$app-apikey=$(arr_key "$app")"
    )
  done

  # Langues des sous-titres + profil par défaut (uniquement si aucun profil n'existe)
  local profiles langs l
  IFS=, read -ra langs <<<"$SUBTITLE_LANGS"
  profiles=$(bz GET /system/languages/profiles) || profiles='[]'
  if [[ $(jq length <<<"$profiles") == 0 ]]; then
    for l in "${langs[@]}"; do form+=(--data-urlencode "languages-enabled=$l"); done
    form+=(
      --data-urlencode "languages-profiles=$(printf '%s\n' "${langs[@]}" | jq -Rsc --arg n "${SUBTITLE_LANGS^^}" '
        split("\n") | map(select(length > 0)) | [{
          profileId: 1, name: $n, cutoff: null, mustContain: [], mustNotContain: [],
          originalFormat: false, tag: null,
          items: to_entries | map({id: (.key + 1), language: .value, audio_exclude: "False",
                                   audio_only_include: "False", hi: "False", forced: "False"})}]')"
      --data-urlencode "settings-general-serie_default_enabled=true"
      --data-urlencode "settings-general-serie_default_profile=1"
      --data-urlencode "settings-general-movie_default_enabled=true"
      --data-urlencode "settings-general-movie_default_profile=1"
    )
    # Fournisseurs gratuits sans compte (OpenSubtitles.com etc. s'ajoutent dans l'UI)
    local p
    for p in podnapisi gestdown embeddedsubtitles; do
      form+=(--data-urlencode "settings-general-enabled_providers=$p")
    done
  fi

  local out
  if out=$(bz POST /system/settings "${form[@]}"); then
    ok "Sonarr + Radarr reliés, sous-titres : $SUBTITLE_LANGS, connexion $ARR_USER"
  else
    warn "Bazarr : réglages refusés ($(api_error "$out"))"
  fi
}

# --------------------------------------------------------------------------- Seerr

SEERR_JAR=''

sr() {
  local method=$1 path=$2 data=${3:-}
  local args=(-H 'Content-Type: application/json')
  if [[ -n $SEERR_API_KEY ]]; then args+=(-H "X-Api-Key: $SEERR_API_KEY"); else args+=(-b "$SEERR_JAR"); fi
  [[ -n $data ]] && args+=(--data "$data")
  http "$method" "http://localhost:$SEERR_PORT/api/v1$path" "${args[@]}"
}

seerr_settings() { dk exec seerr cat /app/config/settings.json 2>/dev/null || echo '{}'; }

seerr_add_arr() {
  local app=$1 root=$2 existing conn test profile body out
  [[ -n ${ARR_READY[$app]:-} ]] || return 0
  existing=$(sr GET "/settings/$app") || existing='[]'
  if [[ $(jq length <<<"$existing") != 0 ]]; then
    info "Seerr → ${app^} : déjà configuré"
    return 0
  fi
  conn=$(jq -nc --arg h "$app" --argjson port "${ARR_INTERNAL_PORT[$app]}" --arg k "$(arr_key "$app")" \
    '{hostname: $h, port: $port, apiKey: $k, useSsl: false, baseUrl: ""}')
  if ! test=$(sr POST "/settings/$app/test" "$conn"); then
    warn "Seerr → ${app^} : test de connexion échoué ($(api_error "$test"))"
    return 0
  fi
  profile=$(jq -c '[.profiles[] | select(.name == "HD-1080p")][0] // .profiles[0]' <<<"$test" 2>/dev/null || echo null)
  if [[ $profile == null ]]; then
    warn "Seerr → ${app^} : aucun profil de qualité trouvé"
    return 0
  fi
  body=$(jq -c --arg name "${app^}" --arg r "$root" --argjson p "$profile" '. + {
    name: $name, activeProfileId: $p.id, activeProfileName: $p.name, activeDirectory: $r,
    tags: [], is4k: false, isDefault: true, syncEnabled: true, preventSearch: false,
    tagRequests: false, overrideRule: [], externalUrl: ""}' <<<"$conn")
  if [[ $app == sonarr ]]; then
    body=$(jq -c '. + {seriesType: "standard", animeSeriesType: "anime", enableSeasonFolders: true,
      monitorNewItems: "all", activeAnimeProfileId: .activeProfileId,
      activeAnimeProfileName: .activeProfileName, activeAnimeDirectory: .activeDirectory, animeTags: []}' <<<"$body")
  else
    body=$(jq -c '. + {minimumAvailability: "released"}' <<<"$body")
  fi
  if out=$(sr POST "/settings/$app" "$body"); then
    ok "Seerr → ${app^} (profil $(jq -r .name <<<"$profile"), $root)"
  else
    warn "Seerr → ${app^} : $(api_error "$out")"
  fi
}

configure_seerr() {
  step "Seerr"
  wait_for Seerr "http://localhost:$SEERR_PORT/api/v1/settings/public" || return 0
  SEERR_JAR=$(mktemp)
  SEERR_API_KEY=''

  local settings out
  settings=$(seerr_settings)
  if [[ $(jq -r '.main.mediaServerType // 4' <<<"$settings") != 2 ]]; then
    [[ -n $JELLYFIN_API_KEY ]] || {
      warn "Seerr : Jellyfin n'est pas prêt, liaison ignorée"
      return 0
    }
    if ! out=$(http POST "http://localhost:$SEERR_PORT/api/v1/auth/jellyfin" -c "$SEERR_JAR" \
      -H 'Content-Type: application/json' --data "$(jq -nc --arg u "$ARR_USER" --arg p "$ARR_PASSWORD" '{
        username: $u, password: $p, hostname: "jellyfin", port: 8096, useSsl: false, urlBase: "",
        email: ($u + "@arr.local"), serverType: 2}')"); then
      warn "Seerr : connexion à Jellyfin impossible ($(api_error "$out"))"
      return 0
    fi
    ok "Jellyfin relié (compte admin Seerr : $ARR_USER)"
    settings=$(seerr_settings)
  fi
  SEERR_API_KEY=$(jq -r '.main.apiKey // empty' <<<"$settings")

  # Bibliothèques Jellyfin : synchronise puis active tout (films + séries)
  local libs ids
  libs=$(sr POST /settings/jellyfin/library/sync) || libs=$(sr GET "/settings/jellyfin/library?sync=true") || libs='[]'
  ids=$(jq -r '[.[] | select(.enabled | not) | .id] | join(",")' <<<"$libs" 2>/dev/null || true)
  if [[ -n $ids ]]; then
    local id all
    all=$(jq -r 'map(.id) | join(",")' <<<"$libs")
    for id in ${ids//,/ }; do
      sr PUT "/settings/jellyfin/library/$id" '{"enabled":true}' >/dev/null ||
        { sr GET "/settings/jellyfin/library?enable=$all" >/dev/null; break; }
    done
  fi
  ok "Bibliothèques Jellyfin : $(jq -r 'map(.name) | join(", ")' <<<"$libs" 2>/dev/null)"

  seerr_add_arr radarr /data/media/movies
  seerr_add_arr sonarr /data/media/tv

  if [[ $(curl -s "http://localhost:$SEERR_PORT/api/v1/settings/public" | jq -r .initialized) != true ]]; then
    sr POST /settings/initialize >/dev/null && ok "Configuration initiale terminée"
  fi
  sr POST /settings/jobs/jellyfin-full-scan/run >/dev/null || true
  rm -f "$SEERR_JAR"
}

# --------------------------------------------------------------------------- orchestration

configure_apps() {
  step "Attente des applis"
  local app
  for app in prowlarr sonarr radarr lidarr; do arr_wait "$app"; done

  configure_qbittorrent

  declare -A roots=([sonarr]=/data/media/tv [radarr]=/data/media/movies [lidarr]=/data/media/music)
  declare -A cats=([sonarr]=tv [radarr]=movies [lidarr]=music)
  for app in sonarr radarr lidarr; do
    [[ -n ${ARR_READY[$app]:-} ]] || continue
    step "${app^}"
    arr_auth "$app"
    arr_root_folder "$app" "${roots[$app]}"
    [[ -n $QB_READY ]] && arr_add "$app" downloadclient QBittorrent qBittorrent "$(qbit_fields "${cats[$app]}")"
  done

  configure_prowlarr
  configure_jellyfin

  if [[ -n $JELLYFIN_API_KEY ]]; then
    step "Notifications vers Jellyfin (rafraîchit la bibliothèque à chaque import)"
    for app in sonarr radarr lidarr; do
      [[ -n ${ARR_READY[$app]:-} ]] || continue
      arr_add "$app" notification MediaBrowser Jellyfin \
        "$(jq -nc --arg k "$JELLYFIN_API_KEY" \
          '{host: "jellyfin", port: 8096, useSsl: false, apiKey: $k, notify: false, updateLibrary: true}')"
    done
  fi

  configure_bazarr
  configure_seerr
}
