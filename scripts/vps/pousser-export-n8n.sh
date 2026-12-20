#!/usr/bin/env bash
# Exporte les workflows n8n DEPUIS LE SERVEUR et les pousse sur la branche
# `export-n8n` du depot. Lance chaque jour par cron (voir
# installer-export-n8n.sh), en root, sur le VPS.
#
# POURQUOI LE SENS EST INVERSE. Jusqu'au 20 decembre 2026, c'etait GitHub qui
# venait lire n8n (.github/workflows/exporter-n8n.yml). Les 28 novembre, 16 et
# 20 decembre, l'executeur GitHub n'a jamais obtenu de connexion : chaque essai
# attendait ~10 s sans reponse, les trois essais du meme executeur echouaient,
# et le travail suivant — un autre executeur, une autre adresse — passait.
# n8n, lui, tournait (ses journaux du 20 decembre le montrent). La coupure est
# donc sur le chemin entrant, pas dans n8n. En partant du serveur, la connexion
# est SORTANTE, vers github.com : ce chemin-la ne depend plus de ce que le VPS
# ou l'hebergeur laissent entrer.
#
# CE QU'IL FAIT.
#   1. Met a jour une copie du depot dans $COPIE, alignee sur `main`.
#   2. Lance scripts/exporter-workflows-n8n.mjs — le MEME script qu'avant, donc
#      la meme normalisation et un diff identique — dans un conteneur Node
#      jetable : le serveur n'a pas besoin de Node installe.
#   3. S'il y a un changement : un commit sur `export-n8n`, pousse en force.
#      GitHub ouvre ou met a jour la PR (exporter-n8n.yml, sur push).
#      S'il n'y en a pas mais qu'une branche d'export perimee traine : il la
#      ramene sur `main`, et GitHub solde la PR devenue sans objet.
#
# CE QU'IL NE PEUT PAS FAIRE : POUSSER SUR `main`. La cle de deploiement a
# l'ecriture sur le depot, mais `main` est protegee et exige une PR. Le diff
# reste la revue, comme avant.
#
# POURQUOI `--force` SANS BAIL. Ce script est desormais le seul a ecrire sur
# `export-n8n` : le workflow GitHub ne pousse plus, il ouvre seulement la PR.
# Chaque passage repart de `main` et decrit l'etat COMPLET de n8n ; il n'y a
# rien a preserver de l'execution precedente.
set -euo pipefail

CONF="${EXPORT_N8N_CONF:-/etc/djiguiflow/export-n8n.env}"
CLE_DEPOT="${EXPORT_N8N_CLE:-/root/.ssh/djiguiflow-export}"
CONNUS="${EXPORT_N8N_CONNUS:-/root/.ssh/known_hosts_github}"
COPIE="${EXPORT_N8N_COPIE:-/opt/djiguiflow-export}"
DEPOT="${EXPORT_N8N_DEPOT:-git@github.com:oulay2002/djiguiflow.git}"
BRANCHE=export-n8n
IMAGE_NODE="${EXPORT_N8N_IMAGE:-node:24-alpine}"

# Le fichier de configuration porte N8N_API_KEY, et en option N8N_API_URL,
# TELEGRAM_ALERTE_TOKEN et TELEGRAM_ALERTE_CHAT_ID. Il reste sur le serveur,
# lisible par root seul.
[ -r "$CONF" ] || { echo "configuration absente : $CONF" >&2; exit 1; }
set -a; . "$CONF"; set +a
[ -n "${N8N_API_KEY:-}" ] || { echo "N8N_API_KEY manque dans $CONF" >&2; exit 1; }

# UN ECHEC QUI NE PREVIENT PERSONNE EST UNE SAUVEGARDE QUI N'EXISTE PAS.
# Avant, GitHub envoyait un mail a chaque echec ; un cron qui echoue ne le fait
# pas. D'ou le message Telegram, sur le meme canal que la sauvegarde complete.
alerter() {
  local texte="$1"
  echo "$texte" >&2
  if [ -n "${TELEGRAM_ALERTE_TOKEN:-}" ] && [ -n "${TELEGRAM_ALERTE_CHAT_ID:-}" ]; then
    curl -s -m 20 -X POST "https://api.telegram.org/bot$TELEGRAM_ALERTE_TOKEN/sendMessage" \
      --data-urlencode "chat_id=$TELEGRAM_ALERTE_CHAT_ID" \
      --data-urlencode "text=$texte" > /dev/null || true
  fi
}
trap 'alerter "EXPORT DES WORKFLOWS N8N EN ECHEC sur le VPS ($(date -u "+%Y-%m-%d %H:%M") UTC, ligne $LINENO). Voir la sortie du cron."' ERR

export GIT_SSH_COMMAND="ssh -i $CLE_DEPOT -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=$CONNUS -o StrictHostKeyChecking=yes"

if [ ! -d "$COPIE/.git" ]; then
  git clone -q --depth 1 --branch main "$DEPOT" "$COPIE"
fi
cd "$COPIE"

git fetch -q --depth 1 origin main
# La branche d'export peut ne pas exister (premier passage, ou PR fusionnee et
# branche supprimee) : ce n'est pas une erreur.
git fetch -q --depth 1 origin "+refs/heads/$BRANCHE:refs/remotes/origin/$BRANCHE" 2>/dev/null || true
git checkout -q -B "$BRANCHE" origin/main
git reset -q --hard origin/main
git clean -qfd n8n/

docker run --rm \
  -v "$COPIE:/depot" -w /depot \
  -e N8N_API_KEY -e N8N_API_URL \
  "$IMAGE_NODE" node scripts/exporter-workflows-n8n.mjs

if [ -z "$(git status --porcelain n8n/)" ]; then
  if git rev-parse -q --verify "refs/remotes/origin/$BRANCHE" >/dev/null \
     && ! git diff --quiet origin/main "origin/$BRANCHE" -- n8n/; then
    # Le depot a rattrape la production, mais la branche porte encore un vieux
    # diff : on la ramene sur `main` pour que GitHub solde la PR.
    git push -q --force origin "HEAD:refs/heads/$BRANCHE"
    echo "aucun changement ; branche $BRANCHE ramenee sur main"
  else
    echo "aucun changement dans n8n depuis le dernier export"
  fi
  exit 0
fi

git add n8n/
git -c user.name="export-n8n (VPS)" -c user.email="noreply@djiguiflow.com" \
  commit -q -m "n8n : etat des workflows au $(date -u '+%Y-%m-%d')" \
            -m "Export automatique depuis le VPS. Le diff est la revue : il ne contient que ce qu'un humain a change dans l'interface n8n."
# Meme contenu que la branche deja poussee : rien a ajouter. Repousser ferait
# tourner le workflow GitHub et toucherait la PR chaque jour pour rien.
if git rev-parse -q --verify "refs/remotes/origin/$BRANCHE" >/dev/null \
   && git diff --quiet "origin/$BRANCHE" HEAD -- n8n/; then
  echo "changement deja en attente sur $BRANCHE ; rien de nouveau"
  exit 0
fi
git push -q --force origin "HEAD:refs/heads/$BRANCHE"
echo "changement pousse sur $BRANCHE : $(git diff --stat HEAD~1 -- n8n/ | tail -1)"
