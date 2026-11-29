# MGLRU on this device — final verdict

Supersedes everything below it. Written 2026-11-29 after the investigation closed,
because this question keeps coming back in the form of a new kernel that "ships
MGLRU and works fine".

## The answer

**MGLRU cannot be used as the default on marble, and no configuration of it beats
the stock LRU here.** Not for lack of effort: six configurations were measured on
the phone, across two MGLRU implementations, two kernel versions, and with and
without AEGIS. The page-table walk freezes the device every time, and without the
walk the feature is slower than what it replaces.

`CONFIG_LRU_GEN=y` stays in the tree, `CONFIG_LRU_GEN_ENABLED` stays off, and the
walk is never enabled by default. At boot `/sys/kernel/mm/lru_gen/enabled` reads
`0x0000`.

## The evidence

| configuration | implementation | result |
|---|---|---|
| walks on, direct reclaim | ACK 2022 backport, 5.10.274 | froze ~15 s after the PIN |
| walks on, kswapd only | ACK 2022 backport, 5.10.274 | froze later, same session |
| walks on | **ported 6.1 generation**, 5.10.274 | hard lockup, ~2 min, load 1.8, `D=0` |
| walks on, kswapd-guarded | ported 6.1 generation, 5.10.274 | froze at the lock screen on first boot |
| walks on | ported 6.1 generation, 5.10.275 | froze after the PIN |
| walks on | **ACK's MGLRU (FleurX-GKI v1.11)**, 5.10.275 | **froze the same way** |
| core only, `min_ttl` 0 | ported 6.1 generation | stable 5 h, ~6,000 file refaults/s |
| core only, `min_ttl` 1 s | ported 6.1 generation | 75 OOM kills in one stretch |
| core only, `min_ttl` 5 s | ported 6.1 generation | 7 OOM kills/min — the app-switch stutter |
| MGLRU off (stock LRU) | — | 0 OOM kills, smooth |

The FleurX row is the one that settles it. FleurX is a *different* implementation
(ACK's, `force_scan`, refs present), on a *different* tree (plain ACK), at a
*different* version (5.10.275), with *different* tuning (no AEGIS, HZ 250) — and
it froze the same way. That rules out our port, our tree, our tuning and our
version in one experiment.

## Why the walk is the part that kills it

Two functions are easy to confuse, and the distinction cost three builds:

- `lru_gen_look_around()` runs inside the **rmap walk during eviction**, only
  promotes, and is entered with the PTE lock held. Guarding it — first against the
  PTL→LRU inversion, then to kswapd only — changed nothing.
- `walk_mm()`/`walk_pmd_range()` is the **ageing walk**: kswapd iterates every
  process's page tables from `try_to_inc_max_seq()`. This is what freezes the
  device, and it is what `LRU_GEN_MM_WALK` gates.

Guarding `look_around` twice, on two different generations, never touched the
function that matters. That is the lesson worth keeping from this file.

## Why "just use core only" is not the fallback

Without the walk, hot pages are never promoted, so they age out and are evicted
and re-faulted:

```
idle       ~380 file refaults/s
in use     ~6,000 file refaults/s
MemAvailable  1.7 GB of 11.4 GB
pgsteal_kswapd ~7,900 pages/s
```

`lru_gen_min_ttl` looks like the fix — it cut refaults to 1,732/s at 1 s and
771/s at 5 s — until `oom_kill` was watched:

```
min_ttl 5 s   oom_kill 847 -> 854 in 60 s   (MemAvailable still 1.8 GB)
min_ttl 0     oom_kill 889 -> 889
MGLRU off     oom_kill 889 -> 889
```

Holding ageing back starves reclaim while gigabytes are free, so the kernel OOM
killer shoots apps underneath the user. That is the "delay stutter when changing
apps". A floor is only safe when the walks exist to promote pages first.

## Rules for the next device

1. Do not enable `LRU_GEN_ENABLED` on a device where pstore/netconsole are not
   verified working. Six hangs produced no trace because ramoops could not find
   its reserved-memory node (`error -22`) and netconsole was not compiled.
2. Test the walk alone first, with `echo 3`, and if the device freezes once, stop.
   Do not port a newer implementation hoping it differs — that was tried.
3. A shipping kernel that advertises MGLRU is not evidence that it survives a
   PIN. FleurX shipped it and froze.

---

# Earlier notes (kept for the code reading, superseded above)

Notes for the 5.10.272 backport that lived on `unbothered-5.10` as a merge plus
one commit. Everything here is read off `mm/vmscan.c` at `b63ed8289`, not off a
blog post.

## What came in

`mglru-5.10` (Arkael's branch off the same `8eab6f338` base) merged 3-way into
the main line: Google's BACKPORT series plus the fixes that followed it
(cgroup-migration crash, workingset accounting, per-zone reclaim, inc_min_seq
race, CMA pages, retry-writeback, the two ANDROID swap fixes).

Clean merge, tree `6d6587f6`, `config.significant.diff` 0 bytes. About 3000
lines of `mm/vmscan.c` plus 800 of `mm/Kconfig`, `mm/Makefile`,
`include/linux/mmzone.h`, `mm/huge_memory.c`, `mm/memory.c`, `mm/rmap.c`.

## The four capabilities

`/sys/kernel/mm/lru_gen/enabled` is a bitmap, not a boolean:

| bit | name | what it does |
|---|---|---|
| `0x1` | `LRU_GEN_CORE` | generations replace the active/inactive LRU lists |
| `0x2` | `LRU_GEN_MM_WALK` | **walks page tables during aging to promote touched pages** |
| `0x4` | `LRU_GEN_NONLEAF_YOUNG` | skip non-leaf page-table entries with no young children |
| | `LRU_GEN_STATS` | a Kconfig symbol referenced zero times in `vmscan.c`. Not a knob. |

Reading back `0x0001` means: generations, and no page-table walk.

## Why core-only is the wrong half

Aging is `try_to_inc_max_seq()`. Its first decision:

```c
	if (!force_scan && !(arch_has_hw_pte_young() && get_cap(LRU_GEN_MM_WALK))) {
		success = iterate_mm_list_nowalk(lruvec, max_seq);
		goto done;
	}
```

With the walk capability off, aging advances generations without discovering
which pages were touched — so the generation a page sits in says nothing about
how hot it is, and the eviction policy is choosing from noise.
