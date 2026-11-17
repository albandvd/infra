# secrets/

Tout fichier `*.sops.yaml` ici est chiffré avec [SOPS](https://github.com/getsops/sops) +
[age](https://github.com/FiloSottile/age) — voir `.sops.yaml` à la racine pour la règle de
chiffrement. La clé age privée vit uniquement dans Bitwarden et dans
`~/.config/sops/age/keys.txt` du MacBook : jamais dans ce repo.

Éditer un fichier : `sops secrets/<fichier>.sops.yaml` (ouvre un éditeur avec le contenu
déchiffré, rechiffre à la sauvegarde). Ne jamais écrire le contenu en clair sur disque.

## Contenu

| Fichier | Contenu | Consommé par |
|---|---|---|
| `cloudflare.sops.yaml` | `cloudflare_tunnel_token` | rôle `stack` (écrit `~/infra/.env` sur la VM) |
| `tailscale.sops.yaml` | `tailscale_auth_key` (secret du client OAuth, scope `auth_keys`, tag `tag:homelab`) | rôle `tailscale` |
| `ssh_host_key.sops.yaml` | `ssh_host_ed25519_key`, `ssh_host_ed25519_key_pub` | rôle `ssh_host_key` (identité SSH permanente de la VM) |
| `apps/<app>.sops.yaml` | variables du `.env` de la démo `<app>` | futur rôle par démo, à écrire quand une démo en a besoin |

`apps/` est un emplacement prévu, pas encore utilisé : aucune démo actuelle (whoami, homepage)
n'a de secret à injecter. Le jour où l'une en a besoin, le schéma est : un fichier
`apps/<app>.sops.yaml` avec les clés du `.env`, une tâche Ansible qui le déchiffre et écrit
`/srv/apps/<app>/.env` en mode 600 — jamais le script `homelab-deploy` de la CI, qui ne pose
aucun secret.
