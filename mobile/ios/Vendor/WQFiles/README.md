# Vendored: WQ Files sandbox-escape core (GPL-3.0-or-later)

These files are an unmodified copy of the sandbox-escape core from
[WQFiles](https://github.com/kolbicz/WQFiles) by Christoph Kolbicz, used by
AgentDock Workbench's iPhone app so a paired desktop node can reach files
outside the app sandbox while sharing a user-selected scope.

| Field | Value |
| --- | --- |
| Upstream | `https://github.com/kolbicz/WQFiles` |
| Commit | `7f798cdc66699e2de06f51429bb58f497f287845` (2026-12-25) |
| License | GPL-3.0-or-later (see `LICENSE` in this directory) |
| Upstream file list | `WQAccess.{h,m}`, `WQHotdog.{h,m}`, `WQLaunchServices.{h,m}`, `WQCore.{h,m}`, `WQLocalization.{h,m}`, `WQAccessSafety.h`, `WQScanJournal.h` |

## Techniques

- **worse_query** (Taj C / forcequit, <https://github.com/forcequitOS/worse_query>,
  GPL-3.0-or-later) — iOS 26.0–26.7.3 / 27.0–27.3 beta 1; needs an App Group
  entitlement so the app can ask the container manager for a sandbox extension.
- **hotd0g** (Simon Münch / lostfnm, <https://github.com/lostfnm/hotd0g>,
  GPL-3.0-or-later, commit `74196365492f8c1132587869b60984aa7f8ab978`) —
  iOS 15.0 and later, including builds where worse_query is patched
  (iOS 27.3 beta 2+). Needs no special entitlement; on iOS 18 and later it needs
  a FileProvider "carrier" folder, which the UI lets the user pick once.

`WQAccess.m` chooses the route automatically (worse_query first where it works,
hotd0g otherwise) and keeps a small grant cache. The app only calls the public
functions declared in `WQAccess.h`, `WQHotdog.h` and `WQLaunchServices.h`
(through `WQ/AgentDockWQ.{h,m}`).

## Licensing

The vendored core is GPL-3.0-or-later. The IPA built from `mobile/ios` links
these files and is therefore distributed under GPL-3.0-or-later. The rest of
AgentDock Workbench stays under its Apache-2.0 license. Source for the whole
IPA is this repository (including this directory) at the release tag.

## What the escape can and cannot reach

Reachable (per upstream README): `/private/var/mobile` and mobile-owned
folders under `/private/var/mobile/Containers`, `/private/var/mobile/Media`
and (on iOS 27, partly on 27.2.1) `/private/var/mobile/Library`.

Not reachable: `/private/var/containers/Data/System`, system App Groups,
`/private/var/containers/Bundle/Application`, `/private/var/db`, `/Applications`,
root-owned files, the Keychain, TCC-protected data and live Health data.
