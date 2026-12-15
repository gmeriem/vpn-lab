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
| Configuration as code | An idempotent **Ansible** playbook (roles `common`, `wireguard`, `nftables`) installs packages, creates the keys and generates the nftables rules from Jinja2 templates |

## Requirements

Linux with `iproute2`, `wireguard-tools`, `nftables`, `tcpdump`, and root access (`sudo`).
For the automation part: `ansible` (core) and `yamllint`.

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

## Automation with Ansible

The `ansible/` folder describes the lab's configuration as code. The playbook runs on `localhost` and is split into roles:

```
ansible/
  site.yml                      # variables (port, server IP, peers) + roles
  roles/
    common/                     # packages: nftables, tcpdump, wireguard-tools
    wireguard/                  # keys/ in 0700, one key pair per peer, private keys in 0600
    nftables/                   # server.nft and client.nft from templates + reload handler
    lab_service/                # systemd unit vpn-lab.service from a template + daemon-reload handler
```

```bash
cd ansible
yamllint .                                   # lint all YAML files
ansible-playbook site.yml -K --check --diff  # dry run: show what would change (drift detection)
ansible-playbook site.yml -K                 # apply
```

| Feature | How |
|---|---|
| Idempotence | A second run reports `changed=0`. Key pairs are generated only if missing (`creates:`) |
| Single source of truth | `server.nft` and `client.nft` are **generated** from `roles/nftables/templates/*.j2`: the port and server IP are defined once in `site.yml`. Edit the templates, not the generated files |
| Safe deployment | `validate: nft -c -f %s` checks the rendered rules before writing them: a broken firewall is never written |
| Reload only on change | A handler reloads the rules inside the namespaces only when a template changed, and only if the namespace exists, so a stopped lab does not fail the run |
| Drift detection | `--check --diff` shows any manual change, e.g. a private key left in `0644`; the next run restores `0600` |

`up.sh` still builds the namespaces, the veth pair and the tunnel, and loads the generated `.nft` files.

### Running the lab as a systemd service

The `lab_service` role installs `/etc/systemd/system/vpn-lab.service`, a `oneshot` unit with `RemainAfterExit=yes`:
`ExecStart` runs `up.sh`, `ExecStop` runs `down.sh`, and the service stays `active (exited)` while the lab is up.
The unit is not enabled, so the lab does not start at boot.

```bash
sudo systemctl start vpn-lab              # build the lab
systemctl status vpn-lab                  # active (exited)
journalctl -u vpn-lab                     # output of up.sh / down.sh (health check included)
sudo systemctl stop vpn-lab               # tear it down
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

- Private keys live in `keys/` (directory `0700`, private keys `0600`, enforced by Ansible); `keys/` is in `.gitignore`.
- The lab runs only inside local network namespaces; it is a learning lab, not a production deployment.

## Next steps

- Move the rest of `up.sh` into Ansible (namespaces, WireGuard interface configuration from templates).
- CI with GitHub Actions: `yamllint`, `ansible-playbook --syntax-check`, then the kill switch test.
- **NAT/FORWARD**: route the client to a third "internet" namespace through the server (full tunnel, masquerade).
- Monitoring of tunnel health (handshake age, bytes) with Prometheus-compatible metrics and an alert.
