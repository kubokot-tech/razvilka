[Русский](README.md) · **English**

# Razvilka

[![Latest release](https://img.shields.io/github/v/release/kubokot-tech/razvilka)](https://github.com/kubokot-tech/razvilka/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/kubokot-tech/razvilka/total)](https://github.com/kubokot-tech/razvilka/releases)
[![License](https://img.shields.io/github/license/kubokot-tech/razvilka)](LICENSE)
[![CI](https://github.com/kubokot-tech/razvilka/actions/workflows/ci.yml/badge.svg)](https://github.com/kubokot-tech/razvilka/actions/workflows/ci.yml)
[![Stars](https://img.shields.io/github/stars/kubokot-tech/razvilka)](https://github.com/kubokot-tech/razvilka/stargazers)

IPv4 split tunneling for Keenetic and Netcraze routers. Russian networks go directly through the ISP. Other destinations use a VPN already configured on the router.

## Requirements

You need Entware, root shell access and a VPN client that exposes a Linux network interface. WireGuard, AmneziaWG, OpenVPN and sing-box in TUN mode are supported. PPPoE connections can use a default route without a gateway address.

## Install

Run this in the router’s Entware shell to install the latest release:

```sh
curl -fsSL https://github.com/kubokot-tech/razvilka/releases/latest/download/razvilka-setup.sh | sh -s -- install
```

To pin a release:

```sh
curl -fsSL https://github.com/kubokot-tech/razvilka/releases/download/v1.0.2/razvilka-setup.sh | sh -s -- install
```

From a Mac or Linux computer, you can build the tagged version and install it over SSH. The default Entware SSH port is 222.

```sh
git clone --branch v1.0.2 --depth 1 https://github.com/kubokot-tech/razvilka
cd razvilka
./install.sh root@192.168.1.1
```

## Using Razvilka

- Open `http://razvilka.lan/admin` for the admin panel or `http://razvilka.lan/` for read-only status. If the local name is unavailable, use `http://<router-ip>:98/admin` or `/status` on the same port.
- Add a domain, IPv4 address, subnet or ASN to a routing list. A per-device rule can send only the destinations on the VPN list through a selected tunnel. The other addresses go directly through the ISP.
- Choose how the router handles a VPN outage. Known AI service addresses can be restricted to the VPN. External IPv6 blocking has a separate switch.
- Run `razvilka --version` to check the installed version, `razvilka doctor` for diagnostics and `razvilka backup` to save settings.

## Update and remove

To update the software, run the latest-release install command again. It preserves your lists and settings. The `razvilka update` command refreshes the Russian network list.

Each release includes a SHA256 checksum. To verify a pinned download, save both assets in the same directory, run `sha256sum -c razvilka-setup.sh.sha256`, then run `sh razvilka-setup.sh install` if verification succeeds. [Release assets](https://github.com/kubokot-tech/razvilka/releases)

To uninstall while keeping settings and backups:

```sh
curl -fsSL https://github.com/kubokot-tech/razvilka/releases/latest/download/razvilka-setup.sh | sh -s -- uninstall
```

The additional `--purge` flag also removes saved settings and backups.

[Changelog](CHANGELOG.md) · [Discussions](https://github.com/kubokot-tech/razvilka/discussions) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT license](LICENSE)
