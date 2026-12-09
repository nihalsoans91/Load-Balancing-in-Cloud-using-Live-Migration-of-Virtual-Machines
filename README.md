# Load Balancing in Cloud using Live Migration of Virtual Machines

[![CI](https://github.com/nihalsoans91/Load-Balancing-in-Cloud-using-Live-Migration-of-Virtual-Machines/actions/workflows/ci.yml/badge.svg)](https://github.com/nihalsoans91/Load-Balancing-in-Cloud-using-Live-Migration-of-Virtual-Machines/actions/workflows/ci.yml)

`xen-loadbal` is a threshold-based load balancer for XCP-ng / XenServer pools. On each host it
watches every running guest and:

1. **Scales in place**: it raises or lowers the guest's CPU cap (`xl sched-credit`) and its
   `memory-dynamic-max` (`xe vm-memory-dynamic-range-set`).
2. **Live-migrates** the guest if scaling doesn't fix the problem. Overloaded guests move to the
   next server up; idle guests are consolidated onto the next server down.

| Utilisation           | CPU action                        | RAM action                        |
|-----------------------|-----------------------------------|-----------------------------------|
| ≥ critical (95%)      | cap +20% once, then migrate up    | dyn-max +40% once, then migrate up|
| > high (70%)          | cap +10% up to 2×, then migrate up| dyn-max +20% up to 2×, then migrate up |
| ≤ low (10%)           | cap −20% up to 2×, then migrate down | dyn-max −20% up to 2×, then migrate down |

CPU utilisation is measured relative to the guest's cap. RAM utilisation is memory in use inside
the guest, so it needs the guest tools (PV drivers) installed. Guests that don't report it are
skipped for RAM. All thresholds and steps can be configured.

## Requirements

- Run in dom0 of an XCP-ng / XenServer host, as root (`xe`, `xl`)
- bash ≥ 4, awk, flock (util-linux)
- Shared storage (e.g. NFS SR) so that guests can be live-migrated
- Hosts named `<HOST_PREFIX><N>` (default `server1`, `server2`, …)

## Install

```sh
sudo make install                       # /usr/local/sbin/xen-loadbal + systemd unit
sudoedit /etc/xen-loadbal/loadbal.conf  # set SERVER_ID (and SERVER_COUNT) for this host
sudo xen-loadbal --once --dry-run       # check which actions it would take
sudo systemctl enable --now xen-loadbal
journalctl -u xen-loadbal -f
```

## Usage

```
xen-loadbal [options]
  -s, --server N      Number of this server in the pool (overrides SERVER_ID)
  -c, --config FILE   Config file (default /etc/xen-loadbal/loadbal.conf)
  -1, --once          Run a single pass and exit
  -i, --interval SEC  Seconds between passes (default 30)
  -n, --dry-run       Log actions without applying them
  -d, --debug         Verbose logging
```

See [`etc/loadbal.conf.example`](etc/loadbal.conf.example) for every setting. Settings can also be
given as environment variables. Uncapped guests (cap 0) are left alone unless you set
`CPU_CAP_INITIAL`. The original script set every guest to a cap of 10 at startup, which you can
reproduce with `CPU_CAP_INITIAL=10`. Set `METRICS_FILE` to record per-pass utilisation as CSV.

## Development

```sh
make lint   # shellcheck
make test   # tests/run.sh: runs the balancer against mock xe/xl, no Xen needed
```

## Background

The project report is in [`Documentation/`](Documentation/).

In this project, we have implemented a cloud architecture which consists of Xen Cloud Platform enabled servers with virtual machines installed on each server, a network file system and client machines which support remote connection. We conducted experiments by generating load using load generating tools such as stress, lookbusy and CPUbusy. Based on the experiments conducted, we have observed that the load balancing algorithm, by using the features of scaling and migration has considerably improved the performance of the virtual machine in terms of response time and in terms of usage of CPU resources. Certain problems that were encountered during the course of the project dealt with incongruity of processor architecture, the need of a network file system server for live migration, absence of Para-virtualization drivers on most of the Linux kernels, the need to switch from Citrix XenCenter to XCP because of certain restrictions placed by Citrix.
Now that we have been successful in migrating a virtual machine from one XCP platform to another XCP platform, it seems feasible in implementing the migration of a virtual machine to a completely different platform such as KVM, VMware. We can also consider the possibility of migrating a virtual machine based on power consumption as well as based on past usage history in the future.

Problem Definition: Let P be a pool containing n number of servers namely S1, S2, S3… Sn. That is P= {S1, S2, S3…Sn}. Let S be one of the servers in pool P where S= {V1, V2, V3…Vm} where V1, V2…Vm are the individual virtual machines.  Let sc and rm be the allocated CPU and RAM respectively for a virtual machine. Hence V1= {sc1, rm1}, V2= {sc2, rm2,}...Vm= {scm,rmm}. Let CPUcmax and RAMcmax be the changeable maximum CPU and RAM respectively that can be allocated. Let CPUmax and RAMmax be the maximum CPU and RAM respectively that can be allocated. Let R = {R1, R2, R3…Rm} be the response time. The problem is to allocate the right amount of sci and rmi with the help of scaling and migration to each virtual machine Vi to ensure that the response time Ri is within the acceptable range.

The objective of our research is to allocate resources efficiently based on the need of the user usage and on the basis of how the user uses the virtual machine. Resource allocation is the process of allocating the required amount computing resources such as CPU, memory and storage to the virtual machine automatically. If there is a scope of allocation of further resources to reduce the load intake of the virtual machines, scaling is performed. Scaling is also performed if the resources are being under-utilized. In case the required amount of resources can’t be allocated, we migrate the virtual machine to another server.
