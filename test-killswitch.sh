#!/usr/bin/env bash
# Test de non-régression du kill switch : quand le tunnel tombe, rien ne doit sortir en clair.
# Témoin indépendant : tcpdump côté serveur (veth-s) compte les paquets ICMP qui arrivent.
# Usage : sudo ./test-killswitch.sh   (le lab doit être monté avec up.sh)
#
# Règle retenue : `ip netns exec` seulement devant les commandes RÉSEAU (ip, ping, tcpdump, nft, wg).
# Les variables, `wait` et les tests [[ ]] appartiennent au script lui-même, pas au namespace.
set -euo pipefail

# --- Paramètres ---
NS_C=client
NS_S=server
VETH_S=veth-s
SERVER_IP=192.168.100.1     # la « box internet » du client
WG_S_IP=10.0.0.1            # cible du ping (normalement joignable seulement par le tunnel)
CAPTURE_SECONDS=5           # durée d'écoute du témoin
CAPTURE=$(mktemp)           # fichier temporaire où le témoin écrit ce qu'il voit

if [[ $EUID -ne 0 ]]; then
    echo "Lance ce script avec sudo : sudo $0" >&2
    exit 1
fi

cd "$(dirname "$0")"

# --- 1. Préparer la panne : route par défaut (la box), puis tunnel coupé ---
# « replace » au lieu de « add » : relancer le test ne plante pas sur « File exists » (idempotence).
ip netns exec "$NS_C" ip route replace default via "$SERVER_IP"
# Erreur corrigée : « ip netns exec client link set … » → il manquait « ip » avant « link ».
ip netns exec "$NS_C" ip link set wg0 down

# --- 2. Lancer le témoin en arrière-plan (&) : sinon le script attend la fin de tcpdump avant de pinger ---
ip netns exec "$NS_S" timeout "$CAPTURE_SECONDS" tcpdump -l -n -i "$VETH_S" icmp 2>/dev/null > "$CAPTURE" &
# Erreur corrigée : « ip netns exec server TCPDUMP_PID=$! » → une variable vit dans le script, pas dans un namespace.
TCPDUMP_PID=$!
# Erreur corrigée : « sleep 10 » → le témoin n'écoute que 5 s : au moment du ping il était déjà éteint,
# il comptait 0 et le test disait OK même avec une fuite (faux positif). 1 s suffit pour qu'il démarre.
sleep 1

# --- 3. Tentative de fuite : ping hors tunnel ---
# L'échec du ping est attendu (et ne prouve rien : le pare-feu du serveur bloque aussi l'ICMP) → || true.
ip netns exec "$NS_C" ping -c 3 -W 1 "$WG_S_IP" >/dev/null 2>&1 || true

# --- 4. Attendre la fin du témoin et compter ---
# Erreur corrigée : « ip netns exec client wait … » → wait est une commande interne de bash.
# timeout termine tcpdump avec un code ≠ 0 (124) → || true.
wait "$TCPDUMP_PID" || true
# Erreur corrigée : « ip netns exec client FUITES=$(…) » → même règle que pour TCPDUMP_PID.
# Bug trouvé avec bash -x : tcpdump écrit un saut de ligne vide quand timeout l'arrête,
# donc « wc -l » comptait 1 « paquet » même sans fuite (faux négatif).
# On compte seulement les lignes NON vides (grep -c .) ; grep sort en code 1 s'il trouve 0 ligne → || true.
FUITES=$(grep -c . "$CAPTURE" || true)
CAPTURE_TEXTE=$(cat "$CAPTURE")   # garder les paquets vus, pour pouvoir les montrer en cas d'échec

# --- 5. Remise en état (avant le verdict, pour ne jamais laisser le lab cassé) ---
# Corrigé : sortie jetée, sinon les « OK » de up.sh se mélangent au verdict.
./up.sh >/dev/null
rm -f "$CAPTURE"

# --- 6. Verdict ---
# Erreurs corrigées : « if ip netns exec client "$FUITE" == 0 » →
#   - FUITE au lieu de FUITES (set -u : « unbound variable ») ;
#   - un test bash [[ ]] avec -eq (comparaison de nombres), pas ip netns exec.
if [[ $FUITES -eq 0 ]]; then
    echo "OK : aucune fuite quand le tunnel tombe"
else
    # Erreur corrigée : « "ÉCHEC : "$FUITE" paquet(s)…" » → les guillemets du milieu fermaient la chaîne ;
    # un seul couple suffit, et un message d'échec va sur stderr (>&2).
    echo "ÉCHEC : $FUITES paquet(s) en clair capturé(s) quand le tunnel tombe" >&2
    echo "$CAPTURE_TEXTE" >&2       # un test qui échoue doit dire POURQUOI
    exit 1
fi
