# Changelog

## v0.2.1

### Fixed

- `down` didn't bring the VPN down. It disconnected only a profile marked as wg-vpn's, and the
  mark was a property NetworkManager doesn't have (`connection.description`), so no profile was
  ever marked: `down` removed the kill-switch and left the tunnel up. `down` now always brings
  the connection down, and deletes the profile only if `up` imported it, which the state file
  records (`CONNECTION_IMPORTED`).
- `up` failed and rolled back whenever it had to import the WireGuard config, on the same
  property, and left the imported profile behind; the next `up` then used it as it was. The DNS
  settings (the tunnel as the only DNS route) were never applied. Now they are, except an IPv6
  search domain on a tunnel with no IPv6, which NetworkManager refuses.

### Added

- `test/integration/networkmanager.bats`: wg-vpn against a real NetworkManager, in the
  integration container (`make test-integration`).

### Changed

- The unit tests' `nmcli` is one mock (`test/mocks/nmcli.bash`) that behaves like
  NetworkManager: it keeps profiles, knows which are up, and refuses a property or field
  NetworkManager doesn't have. The mocks it replaces answered anything they were asked.

### Upgrading

A profile imported by 0.2.0 or 0.1.x isn't recorded as wg-vpn's, so `down` brings it down and
keeps it, without the DNS settings. To have wg-vpn import it afresh, run `wg-vpn down`, then
`nmcli connection delete NAME` (NAME is the config file's name without `.conf`).

## v0.2.0

### Added

- `wg-vpn config`: set the WireGuard config (`config wg`) and the subnets that bypass the
  kill-switch (`config subnets`), from a menu or with arguments; `config init` re-runs setup.
- `wg-vpn version`.
- Non-interactive mode (`NONINTERACTIVE=1`, or `CI` set): prompts take their safe default or
  stop, and never hang.
- A kill-switch integration suite (`make test-integration`): the real script against a real
  `ufw` in a container, probing for leaks over IPv4, IPv6, DNS and multicast.
- `SECURITY.md` (what the kill-switch guarantees, and what it doesn't) and `CONTRIBUTING.md`.
- Every stable release carries an AUR `PKGBUILD`, filled in with its version and the tarball's
  hash and signed with the release key (`packaging/`). CI checks it with `makepkg --printsrcinfo`
  and `namcap`.

### Changed

- IPv6 is filtered by UFW instead of being switched off with `sysctl`. `up` requires
  `IPV6=yes` in `/etc/default/ufw`, and the default allowed subnets include `fc00::/7`.
- `up` refuses to arm the kill-switch while UFW is inactive.
- Connections opened before the kill-switch armed are cut (with `conntrack-tools`) instead of
  living on.
- The WireGuard interface is the only DNS route while the VPN is up (`dns-priority -1`,
  `dns-search ~.`).
- Teardown removes only a connection profile wg-vpn imported; one you made yourself is left
  alone.
- `make install` follows the standard `prefix`/`DESTDIR` variables, for packaging.
- What a file says is data: `subnets.list` entries, the WireGuard `Endpoint` and every value in
  the state file are checked before they reach `ufw` or `nmcli`, and `status` no longer sources
  the state file. `config subnets` refuses what isn't an address or CIDR subnet.
- Release tarballs are built with `git archive` (`make dist`) and include the tests. A release
  is linted and tested, kill-switch suite included, before it is signed, and a stable tag must
  be on `main` with a matching `VERSION`.

### Fixed

- `down` with no state file restores the firewall even when the config can't be read.
- A hostname `Endpoint` is refused with an explanation, before anything is changed.
- UFW's output is read correctly in a non-English locale.
- The installed `wg-vpn version` printed `unknown`; `wg-vpn config` with no arguments failed.
- `make install prefix=...` after a plain `make` installed a script that couldn't find its
  libraries.
