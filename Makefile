# Point d'entrée du homelab. Pas besoin de retenir les commandes
# Ansible/SOPS : `make help` les liste.

SHELL       := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

ANSIBLE_DIR := ansible
INVENTORY   := $(ANSIBLE_DIR)/inventory/hosts.yml
PLAYBOOK    := $(ANSIBLE_DIR)/site.yml
KNOWN_HOSTS := $(ANSIBLE_DIR)/files/known_hosts
# Chemin absolu : `limactl` est installé par Homebrew sur le Mac mini, mais
# son PATH n'est chargé qu'en shell de login (vérifié le 2026-11-17).
LIMACTL     := /opt/homebrew/bin/limactl

# Sur macOS, sops ne regarde ~/.config/sops/age/keys.txt que si
# $XDG_CONFIG_HOME est positionné ; sinon il retombe sur
# ~/Library/Application Support/sops/age/keys.txt (confirmé le 2026-11-19,
# échec de déchiffrement sans cette variable). On fixe explicitement le
# chemin documenté dans le README plutôt que de dépendre de ça.
export SOPS_AGE_KEY_FILE := $(HOME)/.config/sops/age/keys.txt

.PHONY: help collections bootstrap apply check gitleaks

help:
	@echo "make bootstrap   - VM neuve, jamais jointe au tailnet : rebond via le Mac mini"
	@echo "make apply       - VM existante, deja sur Tailscale (idempotent)"
	@echo "make check       - dry-run (--check --diff), VM existante"
	@echo "make collections - installe/mets a jour les collections Ansible"
	@echo "make gitleaks    - detecte les secrets en clair, historique inclus"

collections:
	ansible-galaxy collection install -r $(ANSIBLE_DIR)/requirements.yml

# --- VM neuve : pas encore sur Tailscale ------------------------------------
# Rebond par le Mac mini vers le port local que Lima réserve à la VM (il
# change à chaque `limactl start`, donc découvert ici, pas codé en dur).
#
# Deux passes, par nécessité et non par confort :
#   1. La VM neuve présente encore la clé d'hôte aléatoire de son premier
#      boot : on se connecte en mode tolérant (UserKnownHostsFile=/dev/null,
#      accept-new) pour restaurer la clé épinglée depuis SOPS et redémarrer
#      sshd. C'est le seul moment de tout le cycle de vie de la VM où une
#      clé non vérifiée est acceptée ; inévitable pour une machine neuve,
#      et volontairement limité à ce rôle précis (--tags ssh_host_key).
#   2. Une fois la clé stable, le playbook complet tourne en vérifiant
#      strictement cette clé contre ansible/files/known_hosts (le même
#      fichier, et la même ligne, que .github/workflows/deploy.yml).
bootstrap: collections
	@PORT=$$(ssh homelab $(LIMACTL) list homelab --format '{{.SSHLocalPort}}' 2>/dev/null); \
	if [ -z "$$PORT" ]; then \
	  echo "Port Lima introuvable (ssh homelab, limactl 2>&1) : la VM 'homelab' tourne-t-elle ?"; \
	  exit 1; \
	fi; \
	echo "Port Lima découvert : $$PORT"; \
	JUMP="-o ProxyJump=homelab -o Port=$$PORT"; \
	echo "--- Phase 1/2 : restauration de la clé d'hôte (connexion tolérante) ---"; \
	EXTRA1=$$(printf '{"ansible_host":"127.0.0.1","ansible_ssh_common_args":"%s -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=accept-new"}' "$$JUMP"); \
	ansible-playbook -i $(INVENTORY) $(PLAYBOOK) --tags ssh_host_key -e "$$EXTRA1"; \
	echo "--- Phase 2/2 : playbook complet, clé d'hôte vérifiée strictement ---"; \
	EXTRA2=$$(printf '{"ansible_host":"127.0.0.1","ansible_ssh_common_args":"%s -o UserKnownHostsFile=%s -o StrictHostKeyChecking=yes -o HostKeyAlias=homelab-vm"}' "$$JUMP" "$(KNOWN_HOSTS)"); \
	ansible-playbook -i $(INVENTORY) $(PLAYBOOK) -e "$$EXTRA2"

# --- VM existante, déjà sur Tailscale ---------------------------------------
apply: collections
	ansible-playbook -i $(INVENTORY) $(PLAYBOOK)

check: collections
	ansible-playbook -i $(INVENTORY) $(PLAYBOOK) --check --diff

gitleaks:
	gitleaks git . --no-banner --redact
