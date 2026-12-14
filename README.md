# vpn-lab

A small, reproducible **WireGuard VPN lab** on a single Linux machine, built to practise the day-to-day work of a
VPN SRE: tunnels, firewalling, leak prevention and automated checks.

Two **network namespaces** act as a VPN client and a VPN server, linked by a virtual cable (veth). The client
reaches the server through an encrypted **WireGuard** tunnel; **nftables** protects the server and acts as a
**kill switch** on the client; a **regression test** proves that nothing leaks in clear text when the tunnel goes down.

## Topology

```
   namespace "client"                                   namespace "server"
 ┌─────────────────────────┐                         ┌─────────────────────────┐
 │ wg0  10.0.0.2/24 ───────┼──── WireGuard tunnel ───┼──────── wg0  10.0.0.1/24│
 │                         │   (encrypted, UDP 51820)│                         │
 │ veth-c 192.168.100.2/24 ├─────────── veth ────────┤ veth-s 192.168.100.1/24 │
 │                         │      ("the internet")   │                         │
 │ nftables: kill switch   │                         │ nftables: default drop  │
 │ (output policy drop)    │                         │ (input policy drop)     │
 └─────────────────────────┘                         └─────────────────────────┘
```

## What it shows

| Topic | How |
|---|---|
| WireGuard | Key pairs per peer (generated once, never committed), `AllowedIPs` /32 on each side (least privilege) |
| Encryption proof | `tcpdump` on `veth-s` shows only UDP 51820; `tcpdump` on `wg0` shows the clear ICMP |
| Server firewall (`server.nft`) | Default drop on input; only loopback, established/related, WireGuard UDP 51820 and traffic from `wg0` are accepted. Loaded **before** WireGuard starts |
| Client kill switch (`client.nft`) | Default drop on output; only loopback, encrypted packets to the server's UDP 51820 and traffic entering `wg0` may leave |
| Idempotent scripts | `up.sh` can be run again and again: it rebuilds the namespaces from scratch and keeps the keys |
| Health check | `up.sh` ends by pinging through the tunnel and checking that the kill switch is loaded |
| Leak regression test | `test-killswitch.sh` simulates a tunnel failure and uses an independent witness (`tcpdump` on the server side) |

## Requirements

Linux with `iproute2`, `wireguard-tools`, `nftables`, `tcpdump`, and root access (`sudo`).

## Usage

```bash
sudo ./up.sh               # build the lab (namespaces, veth, keys, firewalls, tunnel) and run the health check
sudo ./test-killswitch.sh  # prove that nothing leaks in clear text when the tunnel goes down
sudo ./down.sh             # tear the lab down (keys are kept)
```

Manual checks:

```bash
sudo ip netns exec client ping -c 3 10.0.0.1                     # through the tunnel
sudo ip netns exec server tcpdump -n -i veth-s                   # only encrypted UDP 51820
sudo ip netns exec client nft list ruleset                       # the kill switch
```

## How the leak test works

1. Give the client a default route through the "internet" side and bring `wg0` down: this is a realistic tunnel failure.
2. Start `tcpdump` in the **server** namespace on `veth-s`, as an independent witness (the client's own view is not trusted).
3. Ping the server's tunnel address from the client.
4. Stop the witness **after** the ping, count the captured ICMP packets, rebuild the lab, then give the verdict:
   0 packets = OK, anything else = FAIL with the captured packets printed.

The test is checked both ways: it passes with the kill switch, and it fails (packets captured) after `nft flush ruleset`.
A test that cannot fail proves nothing.

## Security notes

- Private keys live in `keys/`, created with restrictive permissions, and `keys/` is in `.gitignore`.
- The lab runs only inside local network namespaces; it is a learning lab, not a production deployment.

## Next steps

- Deploy the lab with **Ansible** (templates for peer configs, handlers to reload nftables, idempotent runs).
- **NAT/FORWARD**: route the client to a third "internet" namespace through the server (full tunnel, masquerade).
- Monitoring of tunnel health (handshake age, bytes) with Prometheus-compatible metrics and an alert.
