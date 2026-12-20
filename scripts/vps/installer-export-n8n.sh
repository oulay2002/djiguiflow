#!/usr/bin/env bash
# Pose l'export quotidien des workflows n8n, lance DEPUIS le serveur. A executer
# en root sur le VPS. Idempotent : le relancer remplace le script et le cron,
# sans recreer la cle ni ecraser la configuration.
#
#   curl -fsSL https://raw.githubusercontent.com/oulay2002/djiguiflow/main/scripts/vps/installer-export-n8n.sh | bash
#
# Il s'arrete deux fois tant qu'il manque quelque chose que lui ne peut pas
# poser : la cle d'API n8n dans le fichier de configuration, et la cle de
# deploiement cote GitHub. Il dit chaque fois quoi faire, puis on le relance.
#
# Pourquoi ce sens-la : voir l'en-tete de pousser-export-n8n.sh.
set -euo pipefail

DEPOT_BRUT="${DEPOT_BRUT:-https://raw.githubusercontent.com/oulay2002/djiguiflow/main/scripts/vps}"
SCRIPT=/opt/djiguiflow-export.sh
CONF=/etc/djiguiflow/export-n8n.env
CLE=/root/.ssh/djiguiflow-export
CONNUS=/root/.ssh/known_hosts_github
CRON=/etc/cron.d/djiguiflow-export-n8n
JOURNAL=/var/log/djiguiflow-export-n8n.log

[ "$(id -u)" = 0 ] || { echo "a lancer en root" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker manque" >&2; exit 1; }
command -v git >/dev/null || { echo "git manque (apt install git)" >&2; exit 1; }

echo "1/5 — le script d'export"
curl -fsSL "$DEPOT_BRUT/pousser-export-n8n.sh" -o "$SCRIPT.tmp"
grep -q 'exporter-workflows-n8n.mjs' "$SCRIPT.tmp" || { echo "le script telecharge n'a pas la forme attendue" >&2; rm -f "$SCRIPT.tmp"; exit 1; }
chmod 700 "$SCRIPT.tmp" && mv "$SCRIPT.tmp" "$SCRIPT"
echo "    $SCRIPT en place"

echo "2/5 — la configuration"
mkdir -p "$(dirname "$CONF")" && chmod 700 "$(dirname "$CONF")"
if [ ! -f "$CONF" ]; then
  umask 077
  cat > "$CONF" <<'MODELE'
# Lu par /opt/djiguiflow-export.sh. Lisible par root seul.
# La meme cle que le secret GitHub N8N_API_KEY (Parametres n8n > API).
N8N_API_KEY=
# Facultatif : l'adresse de l'API n8n, vue depuis le serveur.
# N8N_API_URL=https://n8n.djiguiflow.com
# Facultatif mais conseille : les alertes d'echec, comme la sauvegarde complete.
TELEGRAM_ALERTE_TOKEN=
TELEGRAM_ALERTE_CHAT_ID=
MODELE
  chmod 600 "$CONF"
fi
if ! grep -qE '^N8N_API_KEY=.+' "$CONF"; then
  echo "    Remplis N8N_API_KEY dans $CONF (nano $CONF), puis relance cet installeur."
  exit 2
fi
echo "    $CONF rempli"

echo "3/5 — la cle de deploiement"
if [ ! -f "$CLE" ]; then
  ssh-keygen -q -t ed25519 -N '' -C "export-n8n@vps" -f "$CLE"
fi
# Cle d'hote publiee par GitHub (docs.github.com, « GitHub's SSH key
# fingerprints ») : posee ici plutot que lue par ssh-keyscan, qui croirait
# n'importe quel serveur se faisant passer pour github.com.
echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > "$CONNUS"
chmod 600 "$CONNUS"
if ! GIT_SSH_COMMAND="ssh -i $CLE -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=$CONNUS -o StrictHostKeyChecking=yes" \
     git ls-remote -q git@github.com:oulay2002/djiguiflow.git HEAD >/dev/null 2>&1; then
  echo "    GitHub ne connait pas encore cette cle. Ajoute-la au depot :"
  echo "    Settings > Deploy keys > Add deploy key, titre « export-n8n VPS »,"
  echo "    coche « Allow write access », et colle cette ligne :"
  echo
  cat "$CLE.pub"
  echo
  echo "    Puis relance cet installeur."
  exit 3
fi
echo "    la cle est acceptee par GitHub"

echo "4/5 — un export d'essai"
"$SCRIPT"

echo "5/5 — le cron"
# 5 h UTC, l'heure de l'ancien export : personne ne modifie un workflow a cette
# heure, et la PR attend le reveil.
printf '%s\n' \
  "# Export quotidien des workflows n8n vers GitHub (djiguiflow)." \
  "0 5 * * * root $SCRIPT >> $JOURNAL 2>&1" > "$CRON"
chmod 644 "$CRON"
echo "    $CRON en place ; journal : $JOURNAL"
echo
echo "Pose terminee."
