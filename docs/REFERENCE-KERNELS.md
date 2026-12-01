# What the reference kernels have, and what we took

Written 2026-11-29. Every claim here was checked against the built config or the
source tree, not against a changelog. The point is to stop re-reading the same
release notes looking for something we missed.

## The four kernels we compared against

| kernel | base | MGLRU | root | compiler | verdict |
|---|---|---|---|---|---|
| **FleurX-GKI v1.11** | 5.10.275, plain ACK | on at boot | none (LKM) | Neutron 24.0.0git | froze at the PIN — used as the MGLRU control |
| **Templar v7.5 (NON-BORE)** | 5.10.275 | — | none (vanilla) | XClang 23.1.6 | source of AEGIS v0.2, KFENCE fix, RCU_LAZY |
| **InverseCrown** | 5.10.272, chihiro-main | — | none | clang-12 | older and less tuned than ours on every axis |
| **Bouquet v5.3** | 5.10.275, marble_defconfig | on at boot | none | Slim LLVM | source of the newer MGLRU generation (rejected) |

## Taken

| change | from | where it lives now |
|---|---|---|
| AEGIS v0.2 | Templar `3b714c886` | tree `582e8b16e`, governor file replaced |
| `KFENCE_SAMPLE_INTERVAL=0` | Templar v7.5 config | `configs/tuning.fragment` §16 |
| RCU_LAZY (6.1 series) | Templar tree, 36 of 49 hunks | tree `1a8563c3d`, §17 |
| AEGIS v0.1 itself | Steambot12/aegis-cpuidle, earlier | replaced by v0.2 |
| 5.10.275 | ACK `android12-5.10-lts` `3c6d52210784` | tree `af5f128afbb5`, zero conflicts |

## Already ours, so nothing to take

Checked by grepping our tree at `ack275-rcu`. All of these arrived through the ACK
LTS merge, which is why the last two changelogs read like a description of our own
kernel:

```
binder dbitmap + binder_alloc rework        schedutil rate limits + cached_raw_freq
eventpoll timer slack                      hrtimer lock skip with hres
cpuidle menu (negative sleep, exit latency) osq unlink + cmpxchg ordering
swap shadow_nodes + swapin cond_resched     balance_interval / migrate_misfit
arch_topology min frequency scale           arm64 syscall_get_arguments
vfs break_lease smp_mb fast path            mremap do_munmap skip
filemap_read bounds check
```

## Deliberately skipped, with the reason

| item | why |
|---|---|
| **CASS scheduler** (NeZha) | replaces EAS wholesale — new balancing, RT placement, uclamp integration. Weeks of work, hard to unwind, and no evidence it beats EAS for social scrolling on a 12 GB phone |
| **LZ4 ARM64 asm** (BiFeng) | two blockers: Pzqqt's `lz4p` is gated by `CONFIG_XRING_ZRAM_LZ4P` and serves **zram only** — and we do not build zram, the ROM's vendor module provides it; the other drop (`lib/lz4/lz4armv8/`) patches `lib/lz4/lz4_decompress.c`, which **does not exist in our 5.10 tree** (ours is the single-file `lib/lz4/lz4.c` layout). Rewriting that integration to speed the EROFS decompressor is not worth the risk of a subtle bug in the code path the system image is read through |
| `MADV_POPULATE_READ/WRITE` | a syscall feature, not an optimisation; nothing on this ROM uses it |
| `CFI_PERMISSIVE=y` | Templar's choice; we skip the CFI check entirely instead, which is the setting this phone has always booted with |
| Vorpal governor | their own cpufreq governor; ours is vortexcore and it is part of why the phone feels the way it does |
| zram `zstdn_o` | requires in-kernel zram and shipped modules — the deployment we deliberately avoid |

## The one thing worth remembering from both changelogs

Both of them "tried, then reverted" workqueue power-efficient mode being disabled
— meaning they ended up where we already are (`WQ_POWER_EFFICIENT_DEFAULT=y`) —
and both reverted the sched/pelt "avoid underestimation" patch as no-net-change,
which our ACK tree carries. Neither changelog represented a net advantage over
what this project already ships.

## The base is now final: Linux 5.10.276 (EOL)

kernel.org's own metadata lists `5.10.276` with `iseol: true`, so 5.10 reached
end of life at that tag. For marble that is the end of the road by construction:
the ROM's vendor modules are built for 5.10 GKI, so a newer base is not an option
regardless of what upstream does.

What that means in practice:

- ACK's `android12-5.10-lts` is still at 5.10.275 and will not merge 276, so the
  last release was merged directly from Greg's stable tag (`07cb8213d114`,
  tree `9802237d9176`).
- One conflict, in `include/net/sock.h`, and it needed both sides:

  ```
  1659b53ca86e  net: protect negative destination advice with RCU
                (5.10.276) adds rcu_read_lock() around __sk_dst_get(), which
                dereferences sk_dst_cache under RCU - a real fix.
  054258ff896e  ANDROID: ABI fixup for abi break in struct dst_ops
                (ours) keeps the old negative_advice signature for KMI and casts
                at the call site.
  ```

  Resolved by keeping the cast and adding the RCU protection.

- From here every change is either our own patch or a backport. That is what the
  last two weeks have been anyway (AEGIS v0.2, KFENCE interval, RCU_LAZY), so the
  practical difference is small - but it does mean "wait for upstream to fix it"
  is no longer available for this device.
- Security: no more stable security releases for 5.10. For a personal phone with
  root that is a considered risk rather than an emergency, but it is a risk that
  gets worse with time, and it is the main argument for a newer device.
