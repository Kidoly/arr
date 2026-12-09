# Stack ARR

Stack média auto-hébergée, déployée et configurée **en une commande** :

| Appli | Rôle | Port |
|---|---|---|
| [Jellyfin](https://jellyfin.org) | Lecteur multimédia | 8096 |
| [Seerr](https://docs.seerr.dev) | Demandes de films et séries (ex-Jellyseerr) | 5055 |
| [Sonarr](https://sonarr.tv) / [Radarr](https://radarr.video) / [Lidarr](https://lidarr.audio) | Séries / films / musique | 8989 / 7878 / 8686 |
| [Prowlarr](https://prowlarr.com) + [FlareSolverr](https://github.com/FlareSolverr/FlareSolverr) | Indexeurs (+ contournement Cloudflare) | 9696 |
| [Bazarr](https://www.bazarr.media) | Sous-titres | 6767 |
| [qBittorrent](https://www.qbittorrent.org) | Client torrent, optionnellement derrière [Gluetun](https://github.com/qdm12/gluetun) (VPN) | 8080 |
| [Homarr](https://homarr.dev) | Tableau de bord | 7575 |

## Installation

Sur une machine Linux (Debian, Ubuntu, Fedora, Arch…) :

```bash
git clone https://github.com/Kidoly/arr.git
cd arr
./setup.sh
```

Le script :

1. installe ce qui manque (Docker et le plugin compose via le script officiel, `curl`, `jq`, `openssl`) ;
2. pose quelques questions : dossiers, identifiant et mot de passe, **avec ou sans VPN** ;
3. génère `.env` (mot de passe et clés d'API) et crée l'arborescence ;
4. démarre les conteneurs ;
5. **relie toutes les applis entre elles** via leurs clés d'API (voir ci-dessous) ;
6. affiche les URLs, l'identifiant, le mot de passe et les clés d'API.

Sans aucune question :

```bash
./setup.sh --no-vpn -y                        # valeurs par défaut
DATA_ROOT=/srv/media ./setup.sh --vpn -y      # nécessite vpn/gluetun.env déjà rempli
```

## Ce qui est configuré automatiquement

Un seul identifiant (par défaut `admin`) et un seul mot de passe pour toutes les applis.

- **qBittorrent** : identifiants, téléchargements dans `/data/torrents`, gestion automatique des torrents, catégories `tv`, `movies`, `music`.
- **Sonarr / Radarr / Lidarr** : connexion par formulaire, dossier racine (`/data/media/tv`, `/movies`, `/music`), qBittorrent comme client de téléchargement, notification Jellyfin pour rafraîchir la bibliothèque à chaque import.
- **Prowlarr** : Sonarr, Radarr et Lidarr ajoutés en *Full Sync*, FlareSolverr comme proxy (tag `flaresolverr`), qBittorrent.
- **Jellyfin** : assistant de démarrage, compte administrateur, bibliothèques Films / Séries / Musique, clé d'API.
- **Bazarr** : Sonarr et Radarr reliés, profil de langues (`SUBTITLE_LANGS`, par défaut `fr,en`) appliqué par défaut, fournisseurs gratuits (Podnapisi, Gestdown, sous-titres intégrés).
- **Seerr** : connecté à Jellyfin (compte admin = compte Jellyfin), bibliothèques synchronisées, Radarr et Sonarr comme serveurs par défaut.

Il reste à faire à la main :

1. **Prowlarr** : ajouter tes indexeurs (ils sont synchronisés tout seuls vers Sonarr/Radarr/Lidarr). Pour un indexeur protégé par Cloudflare, ajoute-lui le tag `flaresolverr`.
2. **Homarr** : créer ton compte au premier accès, puis ajouter les intégrations avec les clés affichées par `./setup.sh info`.
3. Optionnel : ajouter un compte [OpenSubtitles.com](https://www.opensubtitles.com) dans Bazarr, ou régler les profils de qualité avec les [TRaSH Guides](https://trash-guides.info/).

`./setup.sh configure` relance la liaison à tout moment, sans créer de doublons.

## VPN

En mode VPN, qBittorrent n'a aucun accès réseau en dehors du tunnel Gluetun (kill-switch). Les autres applis le joignent toujours via le nom `qbittorrent`, ce qui permet de basculer d'un mode à l'autre sans rien reconfigurer :

```bash
./setup.sh vpn on    # demande le fournisseur et les identifiants si vpn/gluetun.env n'existe pas
./setup.sh vpn off
```

Fournisseurs supportés et variables : [wiki Gluetun](https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers). Tu peux aussi copier `vpn/gluetun.env.example` vers `vpn/gluetun.env` et le remplir à la main.

Avec un fournisseur qui propose le port forwarding (ProtonVPN, PIA…), réponds « oui » à la question correspondante : Gluetun transmet automatiquement le port ouvert à qBittorrent.

## Arborescence

Recommandation [TRaSH Guides](https://trash-guides.info/File-and-Folder-Structure/) : téléchargements et médias sont sur le même volume `/data` dans les conteneurs, ce qui permet les **hardlinks** (import instantané, pas d'espace disque en double).

```
${DATA_ROOT}            (/data dans les conteneurs)
├── torrents/{tv,movies,music}
└── media/{tv,movies,music}

${CONFIG_ROOT}          une configuration par appli
├── sonarr/  radarr/  lidarr/  prowlarr/  bazarr/
├── qbittorrent/  jellyfin/  seerr/  homarr/  gluetun/
```

## Commandes

```bash
./setup.sh             # installe / met à jour la config et relie les applis
./setup.sh configure   # relance uniquement la liaison
./setup.sh update      # télécharge les nouvelles images et redémarre
./setup.sh vpn on|off  # bascule le VPN
./setup.sh info        # URLs, identifiants, clés d'API
./setup.sh status      # état des conteneurs
./setup.sh logs sonarr # logs d'un service
./setup.sh down        # arrête tout
```

Tout est stocké dans `.env`, qui n'est pas versionné. Après une modification (port, dossier…), relance `./setup.sh`.

## Dépannage

- **Un port est déjà utilisé** : le script propose un autre port, ou change la variable `*_PORT` dans `.env`.
- **Le VPN ne démarre pas** : `./setup.sh logs vpn`, puis vérifie `vpn/gluetun.env`.
- **Mot de passe changé dans une appli** : remets-le dans `ARR_PASSWORD` (`.env`) pour que `./setup.sh configure` puisse se reconnecter.
- **Accélération matérielle Jellyfin** : décommente le bloc `devices` du service `jellyfin` dans `docker-compose.yml`.

## Migration depuis l'ancienne version du repo

L'ancienne version utilisait `ARRPATH` et un dossier `Downloads` séparé des médias, ce qui empêchait les hardlinks. Le plus simple est de repartir d'une configuration neuve :

1. arrête l'ancienne stack (`docker compose down` avec l'ancien fichier) ;
2. lance `./setup.sh` ;
3. déplace tes médias dans `${DATA_ROOT}/media/{movies,tv,music}`, puis dans Sonarr, Radarr et Lidarr utilise *Bibliothèque → Importer* pour les retrouver.

Readarr a été retiré : le projet est abandonné depuis 2025.
