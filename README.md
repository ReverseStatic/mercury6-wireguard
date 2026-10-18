# mercury6-wireguard

Kernel WireGuard for SigmaStar Mercury6 devices running the vendor Linux
4.9.227 kernel, which ships without source, TUN or netfilter.
Includes an optional shim that moves the vendor's network listeners to
loopback, so the only thing left on the LAN is the WireGuard port (silent to
anyone without a key) and, optionally, SSH as a recovery path.

## Tested hardware

| | Observed on the tested unit |
| --- | --- |
| SoC | SigmaStar Mercury6 (`sstar,mercury6`, board `MERCURY6 SSC019A-S01A-S`) |
| CPU | 2 × Arm Cortex-A53 (part `0xd03`) running AArch32: ARMv7, Thumb-2, NEON, VFPv4, LPAE |
| RAM | 128 MB |
| Kernel | Linux 4.9.227 vendor build, `#61 SMP PREEMPT Fri May 13 19:19:08 CST 2022`, GCC 9.1.0 |
| Module vermagic | `4.9.227 SMP preempt mod_unload ARMv7 thumb2 p2v8` |
| Userspace | glibc 2.30, BusyBox 1.20.2 |

Other firmware builds may use a different kernel. I didn't see any differences across firmwares but check
`cat /proc/version` first. The modules only load on that exact kernel.

## How it works

There is no public source for this kernel, so `kernel/mercury6_defconfig` was
reconstructed: upstream 4.9.227 was configured until the generated code for
153 core kernel functions matched the vendor image's struct offsets, and
`kernel/vendor-memset.patch` reproduces the vendor's `memset` (it has no
`__memzero`). The vendor kernel also lacks `udp_tunnel` and `dst_cache`, so
`wireguard.ko` carries the 4.9.227 `udp_tunnel` and the compat `dst_cache`.

`kernel/vendor-exports.txt` is the vendor kernel's exported symbol list, taken
from `/proc/kallsyms` (`__ksymtab_*`). The build fails if a module needs a
symbol the vendor kernel does not export.

The vendor BusyBox `ip` cannot create a WireGuard link, so a static BusyBox
1.36.1 with only `ip` is installed next to `wg`.

## Prebuilt binaries

`prebuilt/` holds the exact binaries installed on my device, with
`prebuilt/SHA256SUMS`; `scripts/install.sh` uses them when there is no local
build, so installing needs no cross compiler.

## Build

Requires the SigmaStar GCC 9.1.0 (2020.07) `arm-linux-gnueabihf` toolchain,
which is what was tested. Other cross compilers are untested; `wg` must link
against <=glibc 2.30.

```bash
CROSS_COMPILE=/path/to/toolchain/bin/arm-linux-gnueabihf- ./scripts/build.sh
```

Rebuild to verify the prebuilt binaries or to change them. Outputs in
`build/dist/`: `wireguard.ko`, `wg`, `busybox`, `libconfine.so`,
`tun.ko` (optional, for userspace VPNs) and `SHA256SUMS`. Sources are
downloaded over HTTPS and checked against pinned SHA-256 hashes.

## Install

The device needs root SSH. On the peer (any Linux with WireGuard):

```bash
wg genkey | tee peer.key | wg pubkey
```

Then install on the device:

```bash
./scripts/install.sh --host root@192.168.1.50 \
  --address 10.99.0.2/24 \
  --peer-public-key <peer public key> \
  --peer-endpoint 192.168.1.10:51820 \
  --peer-allowed-ips 10.99.0.1/32
```

It prints the device public key, which is generated on the device and never
leaves it. Add the device on the peer:

```ini
[Interface]
PrivateKey = <peer.key>
ListenPort = 51820
Address = 10.99.0.1/24

[Peer]
PublicKey = <device public key>
Endpoint = <device LAN address>:51820
AllowedIPs = 10.99.0.2/32
PersistentKeepalive = 25
```

The device clock starts at 1970 and has no NTP. If it resets, the device
can't start a handshake, so keep `Endpoint` and `PersistentKeepalive` on the
peer too.

Check `wg show` on the peer, then reboot the device. Boot runs
`/config/wireguard/mercury6-wireguard boot` from `/etc/init.d/rcS`.

Everything lives in `/config/wireguard`; the original `rcS` and confinement
launcher are saved in `/config/wireguard/backup`. Remove everything with
`./scripts/install.sh --host root@DEVICE uninstall`.

### SSH only through the tunnel

If the device runs an SSH server, pass its command without `-p`, for example
`--ssh-command "/usr/sbin/dropbear -R -s -g"`.
From the next boot SSH listens only on the tunnel address. If the tunnel
cannot start, or 5 minutes pass without a handshake at any time, SSH moves to
all interfaces so a lost peer or a changed network cannot lock you out; it
returns to the tunnel address after the next handshake. SSH stays key-only in
both states: pass flags that disable password logins, as in the example.
A LAN attacker who can block the tunnel can make SSH reachable on the LAN, but
not log in without a key.

### Listener confinement

To keep vendor listeners off the LAN, name the script that starts the vendor
application and the executables to confine:

```bash
./scripts/install.sh ... \
  --confine-launcher /path/to/vendor/start-script.sh \
  --confine-executables /path/to/vendor/app:/path/to/vendor/helper
```

From the next boot that script exports `LD_PRELOAD=libconfine.so` and
`CONFINE_EXECUTABLES`, so everything it starts inherits them. Inside the
listed executables, `0.0.0.0` binds become `127.0.0.1`; other processes are
unaffected. Find candidates with `netstat -lntup` on the device, and reach a
confined service through SSH over the tunnel, e.g.
`ssh -L 8080:127.0.0.1:PORT root@10.99.0.2`.

The shim is not a security boundary: code running as root can get around it.
UDP client sockets that never call `bind` stay on all interfaces.

## Limits

- The kernel is from 2020 with vendor changes and no updates; WireGuard does
  not fix its vulnerabilities. Keep the device off untrusted networks.
- wireguard-linux-compat is the last WireGuard backport for kernels before
  5.6 and is no longer developed.
- IPv4 only, the kernel has no IPv6.

## License

GPL-2.0-only (see `LICENSE`). The binaries in `prebuilt/` are built from the
pinned sources that `scripts/build.sh` downloads.
