#!/usr/bin/env bash
# Test de non-régression du kill switch : quand le tunnel tombe, rien ne doit sortir en clair.
# Témoin indépendant : tcpdump côté serveur (veth-s) compte les paquets ICMP qui arrivent.
# Usage : sudo ./test-killswitch.sh   (le lab doit être monté avec up.sh)
set -euo pipefail

# --- Paramètres ---
NS_C=client
NS_S=server
VETH_S=veth-s
SERVER_IP=192.168.100.1     # la « box internet » du client
WG_S_IP=10.0.0.1            # cible du ping (normalement joignable seulement par le tunnel)
CAPTURE=$(mktemp)           # fichier temporaire où le témoin écrit ce qu'il voit

if [[ $EUID -ne 0 ]]; then
    echo "Lance ce script avec sudo : sudo $0" >&2
    exit 1
fi

cd "$(dirname "$0")"

# --- 1. Préparer la panne : route par défaut (la box), puis tunnel coupé ---
# « replace » au lieu de « add » : relancer le test ne plante pas sur « File exists » (idempotence).
ip netns exec "$NS_C" ip route replace default via "$SERVER_IP"
ip netns exec "$NS_C" ip link set wg0 down

# --- 2. Lancer le témoin en arrière-plan (&) : sinon le script attend la fin de tcpdump avant de pinger ---
ip netns exec "$NS_S" tcpdump -l -n -i "$VETH_S" icmp 2>/dev/null > "$CAPTURE" &
TCPDUMP_PID=$!
sleep 1                     # laisser au témoin le temps de démarrer avant le ping

# --- 3. Tentative de fuite : ping hors tunnel ---
# L'échec du ping est attendu (et ne prouve rien : le pare-feu du serveur bloque aussi l'ICMP) → || true.
ip netns exec "$NS_C" ping -c 3 -W 1 "$WG_S_IP" >/dev/null 2>&1 || true
# On arrête le témoin seulement APRÈS le ping : l'écoute couvre tout le ping, quelle que soit sa durée.
# || true : si tcpdump était déjà mort, set -e ne doit pas sauter la remise en état.
kill "$TCPDUMP_PID" 2>/dev/null || true

# --- 4. Attendre la fin du témoin et compter ---
# kill termine tcpdump avec un code ≠ 0 (143 = 128 + 15, SIGTERM) → || true.
wait "$TCPDUMP_PID" || true
# tcpdump écrit une ligne vide quand on l'arrête : on compte seulement les lignes NON vides (grep -c .).
# grep sort en code 1 s'il trouve 0 ligne → || true.
FUITES=$(grep -c . "$CAPTURE" || true)
CAPTURE_TEXTE=$(cat "$CAPTURE")   # garder les paquets vus, pour pouvoir les montrer en cas d'échec

# --- 5. Remise en état (avant le verdict, pour ne jamais laisser le lab cassé) ---
./up.sh >/dev/null          # sortie jetée : les « OK » de up.sh ne se mélangent pas au verdict
rm -f "$CAPTURE"

# --- 6. Verdict ---
if [[ $FUITES -eq 0 ]]; then
    echo "OK : aucune fuite quand le tunnel tombe"
else
    echo "ÉCHEC : $FUITES paquet(s) en clair capturé(s) quand le tunnel tombe" >&2
    echo "$CAPTURE_TEXTE" >&2       # un test qui échoue doit dire POURQUOI
    exit 1
fi
