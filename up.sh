#!/usr/bin/env bash
# Monte le lab WireGuard : 2 namespaces (client, server), un câble veth, un tunnel wg0.
# Usage : sudo ./up.sh   (idempotent : on peut le relancer sans rien casser)
set -euo pipefail

# --- Paramètres ---
NS_C=client
NS_S=server
VETH_C=veth-c
VETH_S=veth-s
NET_C=192.168.100.2/24        # adresses « internet » (le câble veth)
NET_S=192.168.100.1/24
SERVER_IP=192.168.100.1
WG_PORT=51820
WG_C_IP=10.0.0.2              # adresses à l'intérieur du tunnel
WG_S_IP=10.0.0.1
WG_PREFIX=24
KEYS=keys
NFT_SERVER=server.nft         # pare-feu nftables du serveur
NFT_CLIENT=client.nft         # kill switch nftables du client

if [[ $EUID -ne 0 ]]; then
    echo "Lance ce script avec sudo : sudo $0" >&2
    exit 1
fi

cd "$(dirname "$0")"          # se placer dans le dossier du script, d'où qu'on le lance

# --- 0. Repartir de zéro (idempotence) ---
# Supprimer un namespace supprime aussi ses interfaces (veth, wg0).
# « || true » évite que set -e arrête le script si le namespace n'existe pas encore.
ip netns del "$NS_C" 2>/dev/null || true
ip netns del "$NS_S" 2>/dev/null || true

# --- 1. Clés (seulement si elles n'existent pas, pour ne pas casser les pairs déjà configurés) ---
mkdir -p "$KEYS" && chmod 700 "$KEYS"
for peer in "$NS_C" "$NS_S"; do
    if [[ ! -f "$KEYS/$peer.key" ]]; then
        (umask 077 && wg genkey > "$KEYS/$peer.key")
        wg pubkey < "$KEYS/$peer.key" > "$KEYS/$peer.pub"
    fi
done

# --- 2. Namespaces et câble veth ---
ip netns add "$NS_C"
ip netns add "$NS_S"
ip link add "$VETH_C" type veth peer name "$VETH_S"
ip link set "$VETH_C" netns "$NS_C"
ip link set "$VETH_S" netns "$NS_S"

# --- 3. Adresses « internet » et allumage (lo aussi) ---
ip netns exec "$NS_C" ip addr add "$NET_C" dev "$VETH_C"
ip netns exec "$NS_C" ip link set "$VETH_C" up
ip netns exec "$NS_C" ip link set lo up
ip netns exec "$NS_S" ip addr add "$NET_S" dev "$VETH_S"
ip netns exec "$NS_S" ip link set "$VETH_S" up
ip netns exec "$NS_S" ip link set lo up

# --- 4. Pare-feu du serveur, chargé avant WireGuard (sécurité par défaut) ---
# Refus par défaut ; seuls lo, les connexions établies, UDP 51820 et ce qui sort du tunnel (wg0) passent.
ip netns exec "$NS_S" nft -f "$NFT_SERVER"

# --- 5. WireGuard côté serveur : écoute sur le port, n'accepte que l'adresse du client ---
ip netns exec "$NS_S" ip link add wg0 type wireguard
ip netns exec "$NS_S" wg set wg0 \
    listen-port "$WG_PORT" \
    private-key "$KEYS/$NS_S.key" \
    peer "$(cat "$KEYS/$NS_C.pub")" \
    allowed-ips "$WG_C_IP/32"
ip netns exec "$NS_S" ip addr add "$WG_S_IP/$WG_PREFIX" dev wg0
ip netns exec "$NS_S" ip link set wg0 up

# --- 6. Pare-feu du client (kill switch), chargé avant WireGuard : rien ne sort en clair ---
# Refus par défaut en sortie ; seuls lo, le transport UDP vers le serveur et ce qui entre dans le tunnel (wg0) passent.
ip netns exec "$NS_C" nft -f "$NFT_CLIENT"

# --- 7. WireGuard côté client : joint le serveur, ne route que l'adresse du serveur ---
ip netns exec "$NS_C" ip link add wg0 type wireguard
ip netns exec "$NS_C" wg set wg0 \
    private-key "$KEYS/$NS_C.key" \
    peer "$(cat "$KEYS/$NS_S.pub")" \
    endpoint "$SERVER_IP:$WG_PORT" \
    allowed-ips "$WG_S_IP/32"
ip netns exec "$NS_C" ip addr add "$WG_C_IP/$WG_PREFIX" dev wg0
ip netns exec "$NS_C" ip link set wg0 up

# --- 8. Vérification : le tunnel passe, le trafic hors tunnel est bloqué ---
if ip netns exec "$NS_C" ping -c 2 -W 2 "$WG_S_IP" >/dev/null; then
    echo "OK : le tunnel fonctionne ($WG_C_IP -> $WG_S_IP)"
else
    echo "ÉCHEC : le ping dans le tunnel ne passe pas" >&2
    exit 1
fi

if ! ip netns exec "$NS_C" ping -c 1 -W 1 "$SERVER_IP" >/dev/null; then
    echo "OK : le ping hors tunnel ne passe pas"
else
    echo "ÉCHEC : le pare-feu laisse passer l'ICMP hors du tunnel" >&2
    exit 1
fi
