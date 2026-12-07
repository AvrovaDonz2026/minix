# RISC-V VirtIO Driver Guide / RISC-V VirtIO 驱动指南

## Overview / 概述

This document describes the current VirtIO driver implementation used by
MINIX on `evbriscv64` (QEMU `virt`), with focus on practical bring-up,
debugging, and acceptance.

本文档说明 MINIX 在 `evbriscv64`（QEMU `virt`）上的 VirtIO 驱动现状，
重点覆盖可落地的启动、调试和验收流程。

## Document Info / 文档信息

- Version / 版本: `1.5`
- Last updated / 最后更新: `2026-12-07`
- Baseline / 基线: `obj.intrgcc`
- Scope / 范围: VirtIO MMIO transport (`virtio_blk_mmio`, `virtio_net_mmio`)

## 1) Scope and Non-Goals / 范围与非目标

In scope / 在范围内:
- VirtIO MMIO transport on QEMU `virt`.
- Block device driver: `virtio_blk_mmio`.
- Network device driver: `virtio_net_mmio`.
- Network stack integration with `lwip` (IPv4 + IPv6 path used in current tests).

Out of scope / 不在范围内:
- VirtIO PCI transport.
- Non-QEMU hardware platform differences.
- VirtIO GPU/Input deep dive (only launch flags may be mentioned).

## 2) Driver Stack Map / 驱动栈映射

Core files / 核心文件:

- MMIO transport header:
  `minix/include/minix/virtio_mmio.h`
- MMIO transport implementation:
  `minix/lib/libvirtio_mmio/virtio_mmio.c`
- Block driver:
  `minix/drivers/storage/virtio_blk_mmio/virtio_blk_mmio.c`
- Net driver:
  `minix/drivers/net/virtio_net_mmio/virtio_net_mmio.c`
- Legacy/common net logic reference:
  `minix/drivers/net/virtio_net/virtio_net.c`
- Service policy (riscv64):
  `minix/releasetools/riscv64/system.conf`
- Boot startup logic (ramdisk profile):
  `minix/drivers/storage/ramdisk/rc`

Library dependencies / 依赖库:
- `virtio_blk_mmio` links `-lblockdriver -lvirtio_mmio -lsys -lmthread`.
- `virtio_net_mmio` links `-lnetdriver -lsys -lvirtio_mmio`.

## 3) MMIO and IRQ Layout / MMIO 与 IRQ 布局

Current constants are defined in `minix/include/minix/virtio_mmio.h`:

- MMIO base: `0x10001000`
- MMIO stride: `0x1000`
- device slots: `8`
- IRQ base: `1` (thus VirtIO IRQs `1..8`)

QEMU `virt` mapping usually appears as:
- slot0: `0x10001000` (commonly block device if enabled first)
- slot1: `0x10002000` (commonly net device)

Actual slot usage is runtime-probed by `virtio_mmio_setup(...)`, not hardcoded
by a single driver instance.

## 4) Service Wiring / 服务编排

### 4.1 system.conf Permissions

`minix/releasetools/riscv64/system.conf` includes:

- `service virtio_blk_mmio` with `UMAP/VUMAP/DEVIO/IRQCTL/PRIVCTL`
  and MMIO range `0x10001000:0x10008000`.
- `service virtio_net_mmio` with `UMAP/VUMAP/DEVIO/IRQCTL/PRIVCTL`
  and MMIO range `0x10001000:0x10008000` (full 8-slot window; the
  per-service `/etc/system.conf.d/virtio_net_mmio` file must match).
- `service lwip` with domain `INET INET6 ROUTE LINK`.
- `service lwip` IPC includes `pm` (required for root credential lookup in
  raw socket path, relevant to `ping/ping6`).

### 4.2 Boot-Time Startup Behavior

In `minix/drivers/storage/ramdisk/rc`:

- `virtio_blk_mmio` and `virtio_net_mmio` are started in `auto` mode by default.
- `auto` mode suppresses expected no-device noise.
- `yes/no` can be controlled through `sysenv`:
  - `virtio_blk_mmio=yes|no|auto`
  - `virtio_net_mmio=yes|no|auto`
- `lwip` is started after `virtio_net_mmio`.
- On RISC-V QEMU, `ethif_bootstrap_riscv_qemu` brings `vio*` up and fills in
  `10.0.2.15/24` and the default route through `10.0.2.2` only when each is
  missing. Archived `eth0`/DHCP settings describe a separate example.
  [ramdisk startup](../minix/drivers/storage/ramdisk/rc#L76),
  [QEMU net options](../minix/scripts/qemu-riscv64.sh#L271), and
  [RISC-V interface bootstrap](../minix/net/lwip/ethif.c#L964).

### 4.3 Network Request Path / 网络请求路径

- libc sends `socket()` to VFS as `VFS_SOCKET`. VFS `do_socket()` uses the
  service-device layer to select the RS-registered per-domain `smap`. `sdev`
  handles SDEV IPC, binds the service-returned socket ID to the file descriptor,
  and completes asynchronous receives. [libc socket syscall](../minix/lib/libc/sys/socket.c#L46),
  [VFS handler](../minix/servers/vfs/socket.c#L176),
  [service-device routing](../minix/servers/vfs/sdev.c#L119), and
  [async receive completion](../minix/servers/vfs/sdev.c#L989).
- `lwip.conf` declares `INET`, `INET6`, `ROUTE`, and `LINK`. `uds.conf` declares
  `LOCAL` for `AF_UNIX`. `lwip` dispatches TCP, UDP, and raw sockets, plus
  route/link operations. The vendored protocol core is built by
  `liblwip/lib/Makefile`. `ifconf.c` handles ioctl, and `tcpsock.c` signals
  receive readiness through `SEV_RECV`. [lwIP domains](../minix/net/lwip/lwip.conf),
  [UDS domain](../minix/net/uds/uds.conf), [dispatch](../minix/net/lwip/lwip.c#L151),
  [protocol core build](../minix/lib/liblwip/lib/Makefile),
  [ioctl handling](../minix/net/lwip/ifconf.c#L866), and
  [TCP receive callback](../minix/net/lwip/tcpsock.c#L1018).
- Network drivers announce `drv.net.*` names through DS. lwIP's `ndev` uses
  `NDEV_SEND` and `NDEV_RECV` IPC with grants and pbuf chains. `libnetdriver`
  copies data through `safecopy`. [driver registration](../minix/lib/libnetdriver/netdriver.c#L59),
  [lwIP registration](../minix/net/lwip/ndev.c#L126), and
  [grant and pbuf path](../minix/net/lwip/ndev.c#L742).
- `virtio_net_mmio` batches RX replenishment and drains used rings on interrupts,
  after TX, and on a periodic tick. Keep `VIRTIO_RING_F_EVENT_IDX` negotiated.
  [VirtIO net implementation](../minix/drivers/net/virtio_net_mmio/virtio_net_mmio.c#L663).

## 5) Build and Refresh Workflow / 构建与刷新流程

For fast iteration on VirtIO path (baseline `obj.intrgcc`):

```bash
TOOLDIR=$(echo /home/donz/minix/obj.intrgcc/tooldir.*)
NBMAKE="$TOOLDIR/bin/nbmake-evbriscv64"

# net + block drivers
"$NBMAKE" -C minix/drivers/net/virtio_net_mmio all install
"$NBMAKE" -C minix/drivers/storage/virtio_blk_mmio all install

# lwip if network behavior is touched
"$NBMAKE" -C minix/net/lwip all install

# rebuild ramdisk + memory service for bootramdisk profile
"$NBMAKE" -C minix/drivers/storage/ramdisk RAMDISK_TESTS=1 image
"$NBMAKE" -C minix/drivers/storage/memory RAMDISK_TESTS=1 all install
```

If testing disk-only boot image:

```bash
OUTPUT=/tmp/minix-rv64-virtio.img \
DESTDIR=/home/donz/minix/obj.intrgcc \
minix/releasetools/riscv64/mkdisk.sh
```

## 6) Runtime Profiles / 运行时轮廓

### 6.1 Scripted QEMU (recommended)

```bash
./minix/scripts/qemu-riscv64.sh \
  -k obj.intrgcc/minix/kernel/kernel \
  -B obj.intrgcc/destdir.evbriscv64 \
  -i /tmp/minix-rv64-virtio.img \
  -n
```

Notes:
- `-n` uses QEMU user-net (`ipv4=on,ipv6=on`) with MAC `52:54:00:12:34:56`.
- Default host forward is `hostfwd=tcp::2222-:22`. Smoke/CI should set
  `NET_HOSTFWD=none` to avoid binding host port 2222.

### 6.2 Direct QEMU (explicit net config)

```bash
qemu-system-riscv64 -machine virt -m 256M -nographic \
  -bios default \
  -kernel /usr/lib/u-boot/qemu-riscv64_smode/uboot.elf \
  -drive if=none,file=/tmp/minix-rv64-virtio.img,format=raw,id=hd0 \
  -device virtio-blk-device,drive=hd0 \
  -netdev user,id=net0,ipv4=on,ipv6=on \
  -device virtio-net-device,netdev=net0,mac=52:54:00:12:34:56
```

## 7) Acceptance Checklist / 验收清单

In-guest quick checks:

```sh
minix-service sysctl srv_status
ifconfig -a
route -n show
```

### 7.1 Block path

Expect / 期望:
- `/dev/c0d0` exists when block device is attached.
- boot log contains:
  - `virtio-blk-mmio: capacity: ... sectors`
  - `virtio-blk-mmio: initialized`

Optional smoke:

```sh
/bin/test_virtio_blk_mmio -p /dev/c0d0 -o 1048576 -s 4096 -b
```

### 7.2 Network path

**Automated coverage**
- `run_tests.sh kernel` and `all` invoke `qemu_net_smoke.py` when prerequisites
  are available. The probe checks `virtio_net_mmio` initialization, MAC,
  12-byte `virtio_net_hdr`, mergeable RX, EVENT_IDX, and 256 RX slots. It runs
  `ifconfig vio0`, pings the IPv4 gateway `10.0.2.2`, and checks IPv6 `ping6 ::1`.
  [test runner](../minix/tests/riscv64/run_tests.sh#L395) and
  [network probe](../minix/tests/riscv64/qemu_net_smoke.py).
- The IPv6 assertion covers loopback only. External IPv6 reachability and
  end-to-end TCP/UDP behavior are outside this probe.

**Optional manual checks**

```sh
ping -c 2 1.1.1.1
```

A dual-VM link-local check can use the following command.

```sh
ping6 -q -c 1 fe80::...%vio0
```

## 8) Common Failure Signatures / 常见故障签名

1. `virtio-blk-mmio: device not found`
- Cause: no block device attached (for example no `-i`/no virtio-blk QEMU device).
- Action: attach disk with `-drive ... -device virtio-blk-device,...`.

2. `WARNING: couldn't start virtio_net_mmio`
- Cause: no virtio-net device attached or startup mode is strict.
- Action: attach `-netdev ... -device virtio-net-device,...` and retry.

3. `ping/ping6: Permission denied` on raw socket path (historical `#34`, closed)
- Cause: policy drift where `lwip` cannot talk to `pm`.
- Action: already fixed; if it regresses, verify `lwip` IPC includes `pm` in:
  - `minix/releasetools/riscv64/system.conf`
  - `minix/net/lwip/lwip.conf`

4. `unable to add mmio mem range` / no `vio0` on disk images (historical `#39`, closed)
- Cause: `/etc/system.conf.d/virtio_net_mmio` overrode RISC-V `system.conf`
  without `PRIVCTL` / IRQ / the full MMIO window (`issue.md` `#39`).
- Action: keep `virtio_net_mmio.conf` aligned with
  `minix/releasetools/riscv64/system.conf`.

5. `hostfwd=tcp::2222-:22` already in use
- Cause: host port conflict.
- Action: set `NET_HOSTFWD=none` or pick a different `hostfwd` port.

6. `-netdev bridge` fails with bridge-helper errors
- Cause: host bridge prerequisites missing (for example `/etc/qemu/bridge.conf`).
- Action: validate functionality with user-net (slirp) first, then configure
  host bridge environment.

7. Gateway ARP with no slirp reply (historical `#76`, closed)
- Cause: QEMU 8.2 `ipv6=on` without `ipv4=on` disables slirp IPv4
  (`net_init_slirp` clears `ipv4` when only IPv6 is present).
- Action: `qemu-riscv64.sh -n` must pass `ipv4=on,ipv6=on`. Do not disable
  EVENT_IDX or ipv6. Hosted nightly `32552319291` and release `32552319287`
  already passed `ping_gw`.

## 9) Implementation Notes for Developers / 开发实现要点

1. Transport bring-up:
- use `virtio_mmio_setup(...)` to probe by VirtIO device ID.
- negotiate features through `exchange_features()` path in
  `minix/lib/libvirtio_mmio/virtio_mmio.c`.

2. Queue ownership:
- descriptor direction is encoded through `vp_addr` LSB in current path
  (read/write marker), so keep buffer-direction handling consistent when adding
  request types.

3. Memory ordering:
- use `virtio_mb()/virtio_rmb()/virtio_wmb()` for descriptor/doorbell ordering
  guarantees on RISC-V.

4. Service policy:
- MMIO drivers need `DEVIO`, `IRQCTL`, `UMAP`, `VUMAP`, and proper MMIO range.
- net path additionally depends on `virtio_net_mmio <-> lwip` IPC chain.

5. Regression gate:
- keep both disk and network profiles in regular smoke runs.
- Run the network smoke with `./minix/tests/riscv64/run_tests.sh kernel`.
  [Section 7.2](#72-network-path) defines its automated assertions and optional
  manual checks.
- QEMU `-netdev` must pass `ipv4=on,ipv6=on` (`issue.md` `#76`).
- Open residuals (`issue.md`): `#78` PLIC init overscan vs QEMU virt 96
  sources; `#79` skip `GUEST_FEATURES_SEL=1` on legacy MMIO; `#80` send
  `CTRL_MAC_TABLE_SET` before PROMISC (QEMU `n->mac` still accepts default
  unicast). Do not disable `EVENT_IDX`. `VIRTIO_MMIO_IRQ(i-1)` is not an
  off-by-one: the scan loop increments `i` after the matching slot.

## 10) Related Docs / 关联文档

- `README-RISCV64.md`
- `RISC64-STATUS.md`
- `docs/RISCV64_KERNEL_BUILD_LOG.md`
- `docs/RISCV64_TEST_MATRIX.md`
- `issue.md`

