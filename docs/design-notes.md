[← Back to README](../README.md)

# Design Notes

## Why This Exists

The slowest part of standing up a new Windows machine is not the install. Setup itself finishes in minutes. What takes the rest of the afternoon is the first trip through Windows Update, where a cumulative update that is months behind gets downloaded, staged, installed and rebooted through, while you sit and watch. Do that on one machine and it is an annoyance. Do it on a lab, a classroom or a rack of hosts and it is the whole day.

The updates can obviously wait until later, and often they are told to. That still breaks the thing that matters, which is getting a production-ready system in front of someone quickly. A machine that is installed but not yet patched is not finished. It cannot be handed over, it cannot be imaged from, and it will pick its own moment to reboot. The work is not gone, it is just deferred to a worse time.

Skipping the updates outright is worse still, and how much worse depends entirely on how old the source media is. A months-old ISO is missing every fix published since it was cut, so the machine is exposed for as long as it stays that way. Age also causes plain compatibility trouble. Older media can be missing the servicing stack a current update expects, which is what `0x800F0823` means when it appears, and driver and feature support that shipped in later revisions is simply not there yet.

Slipstreaming the update into the media instead moves all of that work to a machine that has time for it. The install starts already patched, and the hour it used to cost happens once, on the build machine, rather than once per deployment.

There are two more wins that come along for free.

**The image is a real `install.wim` again.** Where you get the ISO decides what compression it uses. The Media Creation Tool and most consumer download routes hand you `install.esd`, which is LZMS "recovery" compressed. It is much smaller on disk, but every byte has to be decompressed during apply, and that is CPU-bound work that makes Setup noticeably slower on modest hardware. This script converts `install.esd` to an editable `install.wim` before it services anything, and writes an `install.wim` back out by default, so the finished media applies faster than what you started with. `-CompressEsd` is there if you would rather have the small file, which is mostly useful for getting under the 4 GB FAT32 limit on a UEFI USB stick.

**The ISO carries only the editions you actually deploy.** Retail media ships eleven or so editions you will never install, and all of them are paid for in size and in the length of the edition-picker during Setup. By default the build keeps Enterprise, Pro and Home on client media (whichever of the three the media carries), or a single edition on Server, and `-KeepEditions` lets you name exactly what stays. Between that and the component-store cleanup, the output is usually smaller than the source despite carrying months of extra updates.

## Why Build From Media That Is Already Current

Sometimes the answer comes back that the image already has this month's cumulative update, and the script says so and skips it. That is not a wasted run. The cumulative update is the slowest thing a build does, but it is a long way from being most of what a build does.

**Setup and recovery are patched separately from the OS.** Microsoft publishes the Setup Dynamic Update and the Safe OS Dynamic Update to the Update Catalog rather than into the media, on their own schedule, so no ISO is ever current on them no matter how recently it was cut. The Setup DU refreshes the loose Windows Setup files in the media's `sources` folder, and on Windows 11 24H2 and later, media without it can stop at a bare *"Windows 11 installation has failed"* before it gets anywhere near installing. Both Dynamic Updates are selected from releases up to and including the LCU release date, so neither gets ahead of the OS they are being paired with. The Safe OS DU is the only supported way to patch `winre.wim`, which the cumulative update applied to `install.wim` does not touch at all, so a machine deployed from perfectly patched media routinely ends up with a recovery environment months behind the system it exists to repair. Windows does replace the on-disk recovery image eventually, but [only on some rollup updates](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-recovery-environment--windows-re--technical-reference), and if the new image does not fit it shrinks the Windows partition or orphans the recovery partition to make room. Closing the gap on the media instead is deterministic and costs nothing at deployment time, which is why it is on by default and `-SkipWinRE` is the way out.

Before the Safe OS DU goes in, the recovery image gets the servicing stack from the month's cumulative update. That is step one of [Microsoft's procedure](https://learn.microsoft.com/en-us/windows/deployment/update/media-dynamic-update) for `winre.wim`, because a Safe OS update can expect a newer servicing stack than the one the media shipped. How it gets there depends on how the update is packed:

- **Windows 10 and Windows Server up to 2022** pack the servicing stack as its own `SSU-*.cab` inside the cumulative update. The build pulls it out once and applies just that file, which takes seconds.
- **Windows 11 24H2 and later, and Windows Server 2025**, have no separate file to pull out. The build does what Microsoft's procedure does instead: it adds the whole cumulative update to the recovery image, with its checkpoints staged beside it. Only the servicing stack applies to WinRE, and DISM usually ends with `0x8007007E`, which Microsoft documents as a known result to ignore. That one code counts as success here and nowhere else. This costs a few minutes once per ISO, since the serviced recovery image is reused for the other editions, and the cleanup and re-export that follow take back what it adds.

Committing a serviced `winre.wim` appends the update rather than replacing what it supersedes, so the build also runs `/StartComponentCleanup /ResetBase` against the recovery image and re-exports it at maximum compression before it goes back into `install.wim`. Without that the recovery image ships hundreds of megabytes larger than it needs to be, which matters more here than anywhere else on the media: Setup sizes the recovery partition for it at install time, and a layout that hardcodes a small one has nowhere to put the difference. The work is skipped entirely when the recovery image is already at the build the Safe OS DU delivers, which is read from the WIM header without mounting anything.

Every edition carries its own copy of `winre.wim`, so servicing one index leaves the others alone, but on a given medium they are normally the same image. Nothing inside a recovery environment is edition-specific, and the WIM stores the identical copies once. So the build hashes each edition's recovery image before touching it, does the real work for the first one, and drops that serviced result straight into every later edition whose source hashes the same. On three-edition client media that turns three mount, patch, clean and re-export cycles into one. Hashing rather than assuming is what makes it safe: media that really does ship a different recovery image per edition simply misses the cache and gets serviced properly.

The build each recovery image is at gets read from its WIM header, which needs no mount and so happens even under `-SkipWinRE`, and it is reported per edition at the end of the run and written into the build record on the media. That header can be trusted here in a way `install.wim`'s cannot, because the Safe OS DU rebuilds and re-stamps the recovery image rather than patching it in place. It is the one number that says what a machine deployed from this ISO will actually boot into when Windows will not start.

**.NET runs on its own calendar.** The .NET Framework cumulative update is a separate package with its own release cadence, so media that is current on the OS update is usually still behind on .NET.

**Most of the run is not updates at all.** The `install.esd` conversion and the edition trimming above happen at any patch level, and so does everything the build exists to put on the media: drivers with `-DriverPath`, the answer file with `-UnattendPath`, your own files with `-ExtraFilesPath`, and the [build record](reference.md#the-build-record-on-the-iso) that tells whoever finds the ISO a year from now exactly what went into it and what it was made from. Those are the reasons to build a deployment ISO in the first place. The updates are just the part that used to cost an afternoon.

**Asking is cheap, and the answer expires.** Deciding that an image is already patched costs a catalog lookup and a read-only mount rather than a servicing pass, and [`-CheckOnly`](scheduled-runs.md#when-a-run-decides-to-rebuild) answers the question without building anything at all. So the useful way to read a run that skips the update is not "there was no point", it is "the media is still good this month". Point a scheduled task at it and the same run that costs minutes today is the one that catches the next Patch Tuesday on its own, which is the whole reason the rebuild-avoidance model exists.

## Why the ISO Has to Come From You

The script does not download a Windows ISO on its own. You pass one with `-IsoPath` or drop one into the download folder, and if neither is there the run stops and tells you so. The automatic download exists, but it is opt-in behind `-UseFido`, and that is deliberate.

It leans on the community [Fido](https://github.com/pbatard/Fido) helper, which asks Microsoft's software-download servers for a link the same way the download page does. Microsoft treats repeated automated requests as abuse, and blocks are common enough that they should be expected rather than treated as a fault:

- *"Error: Sentinel marked this request as rejected"*
- a *715-123130* error on the download page
- a link that resolves but returns an HTML error page instead of 8 GB of ISO

The block is usually per-IP and temporary, so `-UseFido` retries a few times with a growing delay (`-FidoRetryCount`, two extra attempts by default), and the script can then offer Microsoft's Media Creation Tool because MCT talks to different servers and often still works. Both are workarounds for a problem you can avoid outright, and neither is something to build a monthly routine on.

Making the download opt-in also keeps third-party code out of a default run. Fido is not signed, so the script pins one commit by SHA-256 and also checks its source, size, contents and behaviour before executing it. None of that happens unless you ask for it.

**Download the ISO once, keep it, and point every build at it.** Get it from [microsoft.com/software-download](https://www.microsoft.com/software-download), the Media Creation Tool, the Microsoft Evaluation Center, your Volume Licensing Service Center or a Visual Studio subscription:

```bat
.\Run-Windows-ISO-Updater.bat -IsoPath "D:\ISOs\Win11_25H2_original.iso"
```

That is faster on every run after the first, it does not depend on Microsoft's mood, and it is the only option for Windows Server media and Windows 11 LTSC/IoT Enterprise LTSC, which neither Fido nor MCT serves at all. LTSC media comes from the Volume Licensing Service Center, the Evaluation Center, or a Visual Studio or Visual Studio subscription.

It matters most for scheduled tasks. A blocked link request in an unattended run has nothing to fall back on, since the Media Creation Tool cannot run headless, so a task that depends on the automatic download eventually fails for reasons outside your control. A pristine source ISO kept on disk makes the run deterministic, and every build then re-reads the same source, which is exactly what the [rebuild-avoidance model](scheduled-runs.md#when-a-run-decides-to-rebuild) expects.

The one thing to watch is that a source ISO **ages**. It never stops working, because the cumulative update is cumulative, but media several years older than the update can run into `0x800F0823` (*the image needs a newer servicing stack*). Refresh the source ISO once a year or so, and the drift takes care of itself.

## Why Update an ISO Instead of Building One With UUP dump

I'm aware of [UUP dump](https://uupdump.net/), and it definitely has its place. It's a different answer to a similar problem, so it's worth being clear about where each one fits.

UUP dump builds an ISO from scratch out of the files Windows Update hands out. You pick a build, a language and the editions on its website, and it gives you a small package that downloads those files from Microsoft's servers and assembles them into an ISO with a community converter script, optionally with the latest updates already integrated. This tool goes the other way. It starts from an ISO you already have and updates that ISO in place.

| | This tool | UUP dump |
| --- | --- | --- |
| **Starting point** | An ISO you already have | Nothing. It builds the ISO from Windows Update's files |
| **Media it can work with** | Any Windows 10, 11 or Server ISO: retail, Volume Licensing, Evaluation Center, Visual Studio subscriptions, LTSC and IoT Enterprise LTSC | Whatever Windows Update serves: mainly the consumer and business releases, plus Insider builds |
| **What decides which files are used** | This script, reading the Microsoft Update Catalog | The UUP dump website |
| **What assembles the ISO** | DISM and Microsoft's `oscdimg.exe`, run by one script you can read | A community converter script and the tools it brings with it |
| **Running on a schedule** | Built in: scheduled tasks, profiles, build stamps that skip a run when nothing is new, `-CheckOnly` exit codes and `-AutoClean` | Possible, but you build the automation around it yourself |
| **What it adds** | Drivers, an answer file, your own files, edition trimming, and a record of the build on the ISO | Language and edition choices, including editions the release can be upgraded to |
| **Builds Microsoft hasn't published as an ISO** | No | Yes, including Insider builds and new releases before their ISO appears |

**It keeps the media you already trust.** Plenty of organisations have an approved source for install media, usually Volume Licensing or a Visual Studio subscription, and want exactly that media, just current. This tool updates that ISO and keeps its editions, language and type of media. UUP dump makes a new ISO instead, and it can't make every kind. Windows Update doesn't hand out LTSC, and released Windows Server builds mostly aren't served that way either, so for those, starting from the real ISO is the only route.

**Every file has one source.** Everything a default run downloads comes from Microsoft: the updates from the Update Catalog and `oscdimg.exe` from the Microsoft symbol server, checked against a known hash. The only other thing it contacts is GitHub, to ask for the latest release number of this script, and `-SkipVersionCheck` turns that off. The one exception that downloads code, `-UseFido`, is off unless you ask for it and is pinned by hash. UUP dump also fetches its files from Microsoft, but which files to fetch comes from a third-party website, and the ISO is put together by community scripts. For a home lab that's usually fine. For media you deploy across a company, being able to say where every piece came from, and point at a single script anyone can read, is a lot easier to defend.

**It's built to be left alone.** This tool assumes it'll run from a scheduled task with nobody watching. The build stamp means most runs find nothing new and stop in a minute or two, and a rebuild only happens when Microsoft actually publishes something. You can script UUP dump, but that whole loop of checking, deciding, rebuilding and cleaning up is yours to write.

**It updates the parts that get missed.** A run patches Windows Setup (`boot.wim`) and the recovery environment, adds the .NET update and Setup's dynamic update, and leaves a `\WISO-Build` record on the ISO saying exactly what went in. It also knows which releases have entered Extended Security Updates, whose updates won't install into an offline image, and stops at the last one that does instead of producing a broken build.

**Where UUP dump is the better choice:**

- **You don't have an ISO to start from**, or can't easily get the one you want. This tool needs one, apart from the consumer ISOs `-UseFido` and `-UseMct` can fetch.
- **You want a build Microsoft doesn't publish as an ISO**, such as an Insider build, or a new feature update before its ISO comes out.
- **You want an unusual combination** of languages or editions in one ISO.
- **It's a one-off for your own machine**, where getting the newest build quickly matters more than where every piece came from.

The two aren't really rivals. UUP dump is great for getting a particular build onto a machine, especially one Microsoft hasn't packaged yet. This tool is for keeping the install media you already rely on current, the same way every month, without anyone having to remember to do it.

## How the Already-Patched Check Works

Integrating a cumulative update is the expensive part of a run (mount, apply, component cleanup, re-export), so the script checks whether the image already has that update before downloading it. Re-applying a present update is harmless (DISM returns `0x800f081e`, "not applicable", and the script treats that as success), but it costs the better part of an hour.

The check has to bridge two things that don't reference each other: the image reports a **build and UBR** (for example `26100.4946`), while the Update Catalog reports a **KB number**. The bridge is the KB's own support page, whose title reads `... KB5062553 (OS Builds 26100.4652 and 26200.4652)`. That gives the UBR the update delivers, before anything is downloaded.

Two sources can answer "is the image already at that UBR", and they trade speed against certainty:

- **By default the WIM header decides.** Its `SPBuild` is read without mounting anything, so the check is instant. If it is at or past the update's UBR the update is skipped, otherwise it is integrated.
- **`-VerifyPatchLevel` reads the image itself.** The image is mounted read-only and its real build is read from the `SOFTWARE` hive, which then decides in both directions. The header is wrong on some media (UUP-built and Media Creation Tool images can report `.1` while being fully patched, or a revision they never shipped with), so this is the switch to reach for when a run keeps re-integrating an update the image already has, or when the source ISO did not come straight from Microsoft.
- If the hive was already read earlier in the run (a release the script had no name for), that read is reused for free and wins over the header even without the switch.
- Anything unknown (support page unreachable, title format changed, hive unreadable, out-of-band release missing from the page) **fails open** and the update is downloaded and applied as usual.

Re-applying an update the image already has only wastes time, since DISM reports it as not applicable. The risk worth knowing about is the other direction, a header that claims a newer revision than the image really carries, which the default trusts and `-VerifyPatchLevel` catches.

When the image is already current, the rest of the media is left alone as well: no .NET update, no Setup or Safe OS Dynamic Update, and no `boot.wim` servicing. Media Microsoft published at the latest cumulative update is already internally consistent, with the loose Setup binaries in `sources` matching the ones inside `boot.wim`. Servicing only some of those parts is how the two drift apart, and Windows 11 Setup Dynamic Update can then fail partway through imaging. `-ReapplyUpdates` overrides this and integrates everything regardless, which is why it carries that warning. It is a build-affecting parameter, so turning it on forces exactly one rebuild and the build stamp then stops it repeating until something else changes.

## How a New Windows Release Is Recognised

Every Update Catalog query the script makes is built around a release name, for example `Cumulative Update for Windows 11 Version 25H2 for x64-based Systems`. Nothing in the WIM header carries that name, only a build number, so the two have to be connected somehow.

A lookup table covers the builds that existed when the script was last touched. That is fast and works offline, but on its own it would rot: when 26H2 or 27H2 ships, its build is not in the table, the version token drops out of the query, and the search widens to every Windows 11 release at once. Since several releases are serviced in parallel and their updates all publish on the same Patch Tuesday, the "newest" result is then effectively arbitrary. The update would download, DISM would reject it as not applicable, and the run would finish with a bootable but unpatched ISO.

So when the table has no answer, the script asks the media instead. Setup records the marketing name in the image's `SOFTWARE` hive as `DisplayVersion`, which is the same value `winver` shows, and mounting read-only to read it is the same trick the already-patched check uses. Media from a release that did not exist when this script was written still says exactly what it is.

The cost is one read-only mount, so it is arranged not to be paid twice:

- Builds already in the table skip this lookup entirely and never mount for the sake of naming the release.
- A run that makes no catalog queries (`-SkipUpdates`, or `-UpdatePath` supplying packages directly) never mounts either, because it has nothing to search for.
- The result is cached for the run, so the already-patched check that follows reuses the same read rather than mounting a second time.

If the image has no `DisplayVersion` either, client media falls back to the broad query with a warning, and Server media stops instead. The Server product name without a version reads `Microsoft server operating system`, which matches every Server release ever published, so a broad search there is guaranteed to return the wrong thing.

## Why the Release Never Changes

The release the media starts on is the release it finishes on. A 24H2 ISO comes out as a fully patched 24H2 ISO, never as 25H2, and a 23H2 ISO stays 23H2. The release name read from the image is what every catalog query is built from, so the script only ever looks for that release's updates.

Moving between releases is a different kind of change from patching one, and Microsoft delivers it in two ways:

| Jump | How Microsoft ships it | Can the script do it? |
| --- | --- | --- |
| Between releases that share a code base, such as 24H2 to 25H2 | A small enablement package that switches on features already present but turned off | Not yet. The package can be added to an offline image with DISM, but the script has no logic to find or apply it. |
| Between releases on different builds, such as 23H2 to 24H2 | A new operating system build, 22631 to 26100 in that case | No. No number of updates turns one build into another, so this needs new media. |

To build the newer release, start from media for that release. Pass a 25H2 ISO with `-IsoPath`, or download one with `-UseFido -Release 25H2`. A machine installed from older media is not stuck there either: Windows Update offers it the feature update once it is online, unless policy holds it back.

## Why Both boot.wim Indexes Are Serviced

`boot.wim` never becomes the installed OS (index 1 is Windows PE, index 2 is Windows Setup), so patching it looks like time that could be saved. It isn't, and both indexes get the same treatment as `install.wim`:

- **Secure Boot revocations.** The media's `bootmgfw.efi` and `bootmgr.efi` are taken from index 2. Once a machine has the CVE-2023-24932 revocations in its DBX and SBAT, media carrying pre-revocation boot managers will not boot at all, and that failure happens before Setup starts, so there is nothing to recover from.
- **Setup binary version match.** The cumulative update raises the version of `setup.exe` and `setuphost.exe` *inside* index 2. If those don't match the loose copies in the media's `sources` folder, Windows Setup fails with errors such as "A media driver your computer needs is missing." The script therefore copies the serviced binaries out of index 2 and overwrites the ones on the media, after the Setup Dynamic Update has been applied.

  On Windows 11 24H2 and later, two files are not enough. Setup checks the media's `setuphost.exe` twice. Started from `boot.wim`, it wants the media's Setup files to be its own build, or it stops at *"A media driver your computer needs is missing."* Then it copies `sources` to the target disk and runs `setuphost.exe` there against the engine DLLs beside it (`SetupCore.dll`, `SetupMgr.dll`, `SetupPlatform.dll` and the rest), which must be the same build too, or it fails with a bare *"Windows 11 installation has failed"* and a log that ends without an error. The "Previous version of Setup" option avoids both, because it runs entirely from `boot.wim`.

  Microsoft's procedure copies only `setup.exe` and `setuphost.exe` because it assumes a Setup Dynamic Update from the same month as the cumulative update, which brings the whole engine to that build anyway. When Microsoft skips a month, as in December 2026, the newest Setup DU is older than `boot.wim`, and no single `setuphost.exe` can pass both checks. So the build saves index 2's whole `sources` folder and replaces every `.exe`, `.dll` and `.mui` on the media that `boot.wim` has a **newer** version of, which brings the engine to `boot.wim`'s build in one go. A same-month Setup DU is already that build, so nothing changes then, and nothing is ever downgraded. Files only the Setup DU has, and files with no version such as its compatibility data, stay as it left them. Afterwards the build checks that `setuphost.exe` and `SetupCore.dll` match and warns if they do not.
- **Inbox drivers.** WinPE's storage, NVMe and network drivers come from the cumulative update. An unpatched WinPE on recent hardware can boot to a Setup screen that sees no disks.

Index 1 is serviced as well rather than index 2 alone. It is the repair and recovery environment launched from the media, and leaving two images inside one WIM at different patch levels is a configuration Microsoft neither ships nor tests.

Both indexes get the servicing stack and the cumulative update, but not the .NET cumulative update. WinPE has no .NET Framework to patch, so Microsoft's procedure leaves it out, and offering it anyway only cost a package expansion per index for DISM to answer *not applicable* (`0x800f081e`). Both indexes are cleaned with `/StartComponentCleanup` before `boot.wim` is re-exported. Microsoft's sample adds `/ResetBase` for WinPE, but the re-export takes back most of the space without it.

## What Windows Update Will Still Offer

A machine installed from a freshly built ISO still shows a few pending items on its first check for updates. That is expected rather than a gap in the build: the script integrates component-store packages, and Windows Update also delivers things that are not component-store packages at all. Those cannot be slipstreamed by any means.

- **Standalone tools shipped as an `.exe`.** Some Update Catalog entries are ordinary programs rather than servicing packages. The monthly Malicious Software Removal Tool is the one you will see most often. There is nothing inside them for DISM to bind into an offline image, and a fresh build ships every Patch Tuesday, so a baked-in copy would be superseded within weeks and offered again regardless.
- **Definition updates.** Microsoft Defender's security intelligence and the Windows Security platform updates are classified in the catalog as *Definition Updates*, the same category as virus signatures, and also ship as an `.exe`. They are re-released several times a day, so media is stale before the build finishes.

`DISM /Add-Package` only consumes `.msu`/`.cab` packages that bind into the component store by build number, which is exactly what makes a cumulative update integrable and these not. Passing one to `-UpdatePath` fails its `.msu`/`.cab` check.

So they stay a post-install task. Left alone, Windows Update installs them on its own within a day of the machine going online. If you want them handled deterministically, do it from the answer file rather than the media. [`Examples/autounattend-update-after-setup.xml`](../Examples/autounattend-update-after-setup.xml) does exactly that once setup has finished: it updates Defender's security intelligence, installs whatever Windows Update still offers, and asks the Store to update its apps ([details](unattended-installs.md#finishing-the-updates-after-setup)). To do parts of it by hand instead:

- Pull Defender's platform and intelligence updates with the in-box client, which needs no download URL:
  ```powershell
  & "$env:ProgramFiles\Windows Defender\MpCmdRun.exe" -SignatureUpdate
  ```
- Stop the removal tool being offered at all, if you consider Defender sufficient, by setting `DontOfferThroughWUAU` to `1` under `HKLM\SOFTWARE\Policies\Microsoft\MRT`.

Neither is worth doing in a gold image before sealing: definitions age out while the image sits in storage, so run them at deployment instead.

## Why Windows 10 Stops at the October 2025 Update

Windows 10 version 2004 to 22H2 (builds 19041 to 19045, which includes LTSC 2021) is capped at the October 2025 cumulative update, KB5066791. Every cumulative update for those builds since November 2025 carries an Extended Security Updates licensing step that runs while the update installs. On an image that is not running it stops straight away, and the DISM log says why on an `Info` line thousands of lines before the errors at the end:

```text
CSI    ESU: Offline is not supported HRESULT_FROM_WIN32(1625).
CSI    (F) Failed execution of queue item Installer: Extended Security Updates AI installer ...
CBS    Failed to perform operation.  [HRESULT = 0x80073713 - ERROR_ADVANCED_INSTALLER_FAILED]
```

DISM then reports the image can no longer be serviced, so the edition is discarded and ships with no update at all. The refusal is deliberate: ESU validation cannot run against an offline image, and if it could, editing an image's edition in its registry would get around it. That is why the same failure is reported against [NTLite](https://ntlite.com/community/threads/cant-integrate-cumulative-update-windows-10-enterprise-ltsc-2021.5906/) and on [Microsoft Q&A](https://learn.microsoft.com/en-us/answers/questions/5857080/updating-windows-10-21h2-offline-with-december-202), and why the only answer either gives is to install these updates on the running system. Community tools that suppress the check work by getting around Microsoft's licensing, so the script does not use them.

Capping the search is better than finding out by failing. A failed attempt costs the whole update's install time, discards the image, and would fail the same way on any month after October 2025, so retrying month by month would cost hours to arrive at the same update. An October 2025 image is still far ahead of any Windows 10 media Microsoft ships, and the updates after it install once Windows is running.

The cutoff comes from where the failures start in public reports, which an LTSC 2021 build here confirmed, not from a Microsoft statement. It lives in one place, `Get-OfflineLcuCutoff`, and the build stamp check and recovery ISO build use the same date as the download step so all three agree. The catalog only returns its 25 newest results, which no longer reach back to October 2025, so a capped search asks again with the month in front, `2025-10 Cumulative Update for ...`.

If a supplied update or another release fails the same way, the run spots the `ESU: Offline is not supported` line in the package's DISM log and says no ISO can carry that update, instead of blaming the media.

## Why Windows Server Media Stops Before Extended Security Updates

Each Windows Server release, and the Windows 10 LTSB and LTSC releases that share its build, is capped at the last cumulative update before its Extended Security Updates begin. Support ends on a Patch Tuesday, so that day's update is the last one before ESU, and the catalog is capped at the end of that month. The updates after it install once Windows is running.

| Build | Media | Leaves extended support | Last update in the ISO |
| --- | --- | --- | --- |
| 14393 | Windows 10 LTSB 2016 (client media) | 13 October 2026 | October 2026 |
| 14393 | Windows Server 2016 (Server media) | 12 January 2027 | January 2027 |
| 17763 | Windows Server 2019, Windows 10 LTSC 2019 | 9 January 2029 | January 2029 |
| 20348 | Windows Server 2022 | 14 October 2031 | October 2031 |
| 26100 | Windows Server 2025, Windows 11 24H2 and LTSC 2024 | 14 November 2034 | November 2034 |

Windows Server 23H2 (build 25398) is an Annual Channel release with no ESU, so it is not capped.

Unlike the Windows 10 cap, these are predictions. Windows 7, Server 2008 and Windows 10 ESU updates all refused offline images, so each Server release's are expected to as well, but nobody can try that before the first ESU update is published. The caps are in place ahead of time because they cost nothing until then: no update after a cutoff exists yet, so a cap holds nothing back. It is also the safer way to be wrong. If a cap is unnecessary, the ISO is a month or two behind until its row is removed. If a cap were missing and the prediction held, every build of that release would spend the update's full install time on a failure and ship with no update at all.

The first build after each cutoff settles it. Run it with the first ESU update supplied directly, using `-UpdatePath`, which skips the catalog and so gets past the cap. If DISM logs `ESU: Offline is not supported`, the cap stays and its comment in `Get-OfflineLcuCutoff` is marked confirmed. If the update installs, its row is removed. Windows 10 LTSB 2016 is first: its first ESU update, KB5131291, was published on 10 November 2026, so its cap can be tested now.

Windows 10 LTSB 2016 and Windows Server 2016 are both build 14393, so they get a cap each, chosen by whether the media is Server. LTSB 2016 left support on 13 October 2026, and Server 2016 keeps getting updates until January 2027. The risk is that both install the same update package, and Windows 10 already showed that an ESU step can go into a shared package early: its 22H2 ESU step went into the update LTSC 2021 also installs, while LTSC 2021 was still supported, and refused offline LTSC 2021 images. If KB5131291 refuses an offline Server 2016 image the same way, the Server row moves to October 2026 too. Until that is tested, a failure is still caught after DISM runs: the run spots the ESU refusal, says so, and that edition ships unupdated.

Build 26100 is shared with Windows 11 24H2 and Windows 11 Enterprise LTSC 2024, which leave support earlier. Windows 11 has no ESU program, so their end dates are not expected to add an ESU step, and the cap follows Server 2025. Windows 10 is a warning, though: its 22H2 ESU step went into the update LTSC 2021 shares while LTSC 2021 was still supported. If a 26100 update starts refusing offline images before 2034, that is the likely reason, and the run's ESU tip will say so.

ESU updates are only offered by Windows Update to a server enrolled in Extended Security Updates, so a server built from one of these ISOs stays at its cutoff unless it is enrolled. The ISO cannot change that either way.

## How the Dynamic Updates Are Told Apart

Windows 11 titles its Dynamic Updates *Setup Dynamic Update* and *Safe OS Dynamic Update*. Windows 10 and Windows Server title both plain *Dynamic Update*, so a filter on the words finds neither, and their sizes cannot be trusted to tell them apart: in July 2025 the Windows 10 Safe OS update was 13 MB and the Setup one 22 MB. Each update's catalog details page does say which it is. Its description reads `ComponentUpdate:` for a Safe OS update and `SetupUpdate:` for a Setup one, which matched the Microsoft support page for every Windows 10 and Server update checked. The script reads those descriptions newest first and stops at the first one of the kind it wants, so it is usually one or two requests, made to the same site the search already uses. The support pages themselves are not used, because support.microsoft.com answers Windows PowerShell 5.1 once and then refuses it.

The catalog search also matches words loosely, so a Windows 10 22H2 query returns the Windows 11 22H2 and Server 21H2 Dynamic Updates too. A result is only taken when its title names the media's own product and architecture.

## Why Preview Updates Are Left Out

Late each month Microsoft publishes an optional *"Cumulative Update Preview"*, the same rollup that will ship as next month's Patch Tuesday update, released early for organisations that want to test it. The catalog returns it alongside the real one and it is always the newer entry, so picking newest-first would quietly grab it every time. The default is to pass it over.

The reason is that media is not a test machine. An ISO built from a preview installs a build Windows Update will not offer anyone until the following Patch Tuesday, which puts the deployed machine ahead of the fleet it is joining and of whatever your patch baseline is measured against. A preview is also, by Microsoft's own description, not fully validated. It is the wrong thing to stamp into media that will be reused for months.

`-IncludePreview` turns the filter off when testing a coming update against your image is the point. It applies to every catalog query the run makes rather than just the cumulative update, because a preview month is a state to test in, not a package to mix into an otherwise stable set. Because the flag changes what ends up inside the ISO, it is part of the build parameter set, so turning it on or off forces a rebuild rather than the next run deciding nothing has changed.

The title filter that identifies a cumulative update deliberately accepts the "Preview" wording and lets the preview filter make the decision. Excluding previews by making the pattern fail to match them would work by accident, and it would mean `-IncludePreview` silently did nothing.

## Why Not Re-Update an ISO This Script Built

Feeding last month's output back in as next month's input looks like it should save time. It doesn't, and it costs you things that are hard to get back. **Keep the original Microsoft ISO and rebuild from it every time.**

The saving isn't real. Cumulative updates are cumulative, so applying October's LCU to pristine media does the same work as applying it to media patched in September. It is one package either way, of roughly the same size, and every expensive step is identical: extraction, the DISM mount, `/Add-Package`, the `/ResetBase` component cleanup, `Export-WindowsImage` and `oscdimg`. The only step chaining skips is downloading the ISO, which you already skip by keeping the source on disk and passing `-IsoPath`.

What it breaks:

- **The rebuild-avoidance model.** [`Test-RebuildNeeded`](scheduled-runs.md#when-a-run-decides-to-rebuild) keys on the source ISO's SHA-256. Every build produces a new output with a new hash, so if that output becomes the next input, the source never matches the stamp, every scheduled run rebuilds, and `-CheckOnly` always reports that a rebuild is needed.
- **Failures compound silently.** When a package won't apply, the script warns that the edition *"kept its original patch level"* and finishes the ISO anyway. Against pristine media that is one build you throw away. In a chain, that image becomes the base for every build after it and the drift is invisible.
- **Some choices can't be undone.** Editions dropped in one build are gone from every descendant, so you could not get Home back without starting over. Media built with `-CompressEsd` cannot be serviced again at all, because recovery-compressed images are not mountable for servicing.

Component store growth, the one argument that would favour a fresh base, is already handled: each serviced edition gets `/Cleanup-Image /StartComponentCleanup /ResetBase`, so superseded components are stripped rather than accumulating build over build.

`/ResetBase` is a deliberate step past Microsoft's own sample, which cleans `install.wim` without it. It makes every update in the image permanent, so a machine installed from the ISO cannot uninstall the cumulative or .NET update it shipped with. That is the intent: the media's patch level is a floor, not something a user or a script can quietly undo. The .NET update goes in before the cleanup for the same reason, so it is made permanent along with the cumulative update.

The intended setup is a pristine ISO kept somewhere permanent, with its own working folder:

```bat
.\Run-Windows-ISO-Updater.bat -RegisterScheduledTask -Schedule PatchTuesday -AutoClean ^
  -IsoPath "D:\ISOs\Win11_25H2_original.iso" -WorkPath "D:\WISO\Win11"
```

`-AutoClean` prunes old outputs and superseded update packages on its own, and because it only deletes files a stamp recorded, the source ISO is never touched.

## Why Re-Exporting Shrinks the Image

Every serviced image in the build gets exported to a new file afterwards, which looks like an expensive copy for nothing. It is the only step that actually makes the file smaller.

A `.wim` is an append-only archive. It holds one shared pool of file resources plus a separate metadata index per image inside it, and DISM never rewrites that pool in place:

- **Servicing appends.** Applying a cumulative update writes the new version of every changed file as a fresh resource at the end of the archive. The old versions are still sitting in the file, they have just stopped being referenced by the image metadata. This is why `install.wim` and `boot.wim` both *grow* during servicing, often well past what the update itself weighs.
- **Deleting does not delete.** `/Cleanup-Image /ResetBase` strips superseded components from WinSxS, and dropping an edition with `-KeepEditions` removes an index. Both only unlink references. The bytes stay exactly where they were.

`Export-WindowsImage` is what rebuilds the file. It reads the metadata for the index you asked for, copies only the resources that index actually points at into a brand new archive, and leaves everything unreferenced behind. That is the entire shrink. Without it, `/ResetBase` reclaims nothing you can measure and the finished ISO ships larger than the media you started from.

Two things come along with the rebuild:

- **Recompression.** The export writes at whatever compression you ask for, so an image that arrived as `Fast` comes out `Max`, or as `recovery` with `-CompressEsd`.
- **Fresh single-instancing.** Resources shared by the remaining editions are stored once again rather than carried as whatever the old layout left behind. This is also why dropping editions saves less than you would expect: most of what you removed was shared with the editions you kept, so only the genuinely edition-specific files go away.

The cost is that an export needs room for a full second copy of the image while it runs. The build checks free space before starting one and skips that particular export with a warning if the drive cannot take it, shipping the serviced but unshrunk image rather than failing the run. `winre.wim` gets the same treatment for a different reason: it has to stay small enough to live in the recovery partition, which servicing can easily push it past.

## Why Two Identical Builds Aren't the Same Size

The finished ISO's SHA-256 changes on **every** build, even from the same source and the same update, because `oscdimg` writes timestamps into the ISO and the output file name embeds the build date and time. Byte-identical output was never a goal. Size, though, should be stable to within a few megabytes, and a bigger gap than that is worth explaining.

Offline servicing writes into the image as it works: `Windows\Logs\CBS`, `Windows\Logs\DISM`, `$WinREAgent` state, temp files. How much it writes depends on how chatty DISM was on that particular run, and all of it is committed and exported with the image. That is the main source of run-to-run size drift, so `-StripImageResidue` clears it just before `Dismount-WindowsImage -Save`:

* Contents of `Windows\Logs\CBS`, `Logs\DISM`, `Logs\DPX`, `Logs\MoSetup`, `Logs\WindowsUpdate`, `Windows\Temp` and `Windows\SoftwareDistribution\Download`, keeping the folders themselves.
* `$WinREAgent`.
* Only the `.log`, `.etl` and `.evtx` files in `Windows\Panther`. The folder is left in place and any XML in it is kept, because a captured image can legitimately keep the answer file that built it there.

Windows recreates all of it on first boot. The same pass also removes `Windows.old`, `$WINDOWS.~BT`, `$WINDOWS.~WS`, `$Recycle.Bin`, `System Volume Information`, `pagefile.sys`, `hiberfil.sys` and `swapfile.sys`, and **warns** when it finds any of them, because none belong in clean Microsoft media. Finding one means the source ISO was built from a captured machine rather than downloaded from Microsoft, which is worth knowing on the first build rather than on the first deployed machine. DISM's default capture exclusion list does not exclude them, so a naive `/Capture-Image` carries them into every deployment.

The switch is off by default because a build that touches nothing inside the image is the easier one to reason about when something goes wrong, and none of this residue affects whether the media installs. Turn it on when consistent ISO sizes matter more than that.

It is still a switch that deletes things out of a Windows image, and the list above is a judgement about what is safe to remove rather than anything Microsoft documents as disposable. Not every file or folder that looks like leftover state is leftover. Some of it exists by design and is read again later by Setup, by first boot or by the recovery environment, and the failure from removing one of those does not show up at build time. It shows up on a machine. **Install once from an ISO built with this switch and confirm Setup, first boot and recovery all behave before deploying from it**, and re-test after a feature update changes what the media contains.

What remains after that is genuine variance in what `/ResetBase` managed to reclaim, which depends on the component store's state at that moment. Running the cleanup more than once does not help, since a completed `/ResetBase` has already removed every superseded component and a second pass rescans the whole store to reclaim nothing. It also runs per edition, so repeating it is expensive.

If two builds still differ by hundreds of megabytes, compare their stamps rather than guessing. A `Result` of `SuccessWithWarnings` means a package failed to apply to at least one edition and that ISO is genuinely under-patched.

## Why the Build Runs One Step at a Time

This section is still being worked out. A full build takes a long time, and I'm doing my best to find ways to make it faster. What follows is where that has got to so far, not a final answer, so it will change as I test more and learn more.

A build takes long enough that running DISM alongside something else looks like an easy win. Most of the run can't overlap, though, because each step needs the result of the one before it:

1. **The ISO has to be extracted before anything is serviced.** DISM works on `install.wim` and `boot.wim`, and they only exist once the media has been copied out of the ISO.
2. **The image has to be read before the updates can be chosen.** The catalog searches go by the build and architecture inside `install.wim`, so the downloads can't start until the media has been extracted and inspected either.
3. **oscdimg packages what DISM finished.** The ISO is built from the serviced and re-exported media folder, so it can't be written while servicing is still changing that folder.

That leaves only a few places where two things could run side by side, and most of them cost more than they save:

- **Servicing `boot.wim` while `install.wim` is being serviced.** This would save roughly the time `boot.wim` takes. It would also need a second mount folder and two DISM processes competing for the same disk, with their output interleaved in the console and the log, and mount recovery and failure handling would have to cope with two mounts at once. It also breaks [Microsoft's documented order](https://learn.microsoft.com/en-us/windows/deployment/update/media-dynamic-update): the Setup Dynamic Update goes into the media first, then `boot.wim` is serviced, and then the media's Setup files are brought up to the serviced `boot.wim`'s build (see [Why Both boot.wim Indexes Are Serviced](#why-both-bootwim-indexes-are-serviced)).
- **Servicing several `install.wim` editions at once.** On media with many editions this could save the most, but every edition lives in the same WIM, and DISM won't mount one image read/write twice. Two processes committing into the same archive isn't safe either, so each edition would first have to be exported to a WIM of its own. The editions also aren't independent: every edition after the first reuses the recovery image serviced with the first one (see [Why Build From Media That Is Already Current](#why-build-from-media-that-is-already-current)), so the first one has to finish before the others can start.
- **Downloading the updates while the ISO downloads.** This saves a few minutes at most, and it only works when the build is known before the image is read, which is only true for an ISO the script has seen before.
- **Building the recovery ISO while the installation ISO is built.** Both are written after servicing ends and neither needs the other, so this is the one overlap that is simple and safe. The recovery ISO is small, though, so the gain is small too.

Running more DISM at once also helps less than it looks. Offline servicing is mostly limited by the disk and by the servicing stack, so two DISM processes sharing one drive rarely finish in half the time. What moves the total more is making each DISM step cheaper: `-ExcludeWorkPathFromDefender` stops real-time scanning of the folders DISM works in, and a fast local drive for `-WorkPath` speeds up every step. The *Time spent on each step* summary at the end of a run shows where the time actually goes, and it is the number to check before deciding any overlap is worth its cost.

If you have timings from your own builds, or have found something that speeds them up, I'd like to hear about it. Real numbers from other hardware are exactly what this part still needs.

## Why PowerShell

A tool like this could be written in almost anything. Most of a build is spent waiting on DISM, downloads and the disk, so the language barely affects how long a run takes. What it does affect is what you need before the first run, how well the language fits the tools the work depends on, and whether you can read what you are about to run as administrator. PowerShell wins on all three.

**It is already there.** Windows PowerShell 5.1 ships with every version of Windows this tool supports, Windows 10 and Server 2016 onward. There is no runtime to install, no package manager, and nothing to unpack. Copy two files onto a fresh build machine or a locked-down server and the first run works. Python, Node or a newer .NET would each be one more thing to install, keep up to date and explain in the requirements, on exactly the kind of machine where installing things is the hard part. PowerShell 7 is supported as well, but never required.

**It is the language the tools already speak.** Nearly everything a build touches is a Windows component with a PowerShell front end or a console tool PowerShell runs natively:

| Job | What the script uses |
| --- | --- |
| Reading, mounting and servicing images | The DISM module (`Get-WindowsImage`, `Mount-WindowsImage`, `Add-WindowsDriver`) and `dism.exe` |
| Mounting the source ISO | `Mount-DiskImage` |
| Downloading | BITS (`Start-BitsTransfer`), with `Invoke-WebRequest` as the fallback |
| Scheduled runs | The ScheduledTasks module |
| Defender, machine and OS details | The Defender module and CIM |
| Copying and building the media | `robocopy.exe` and `oscdimg.exe` |

Any other language would wrap these same commands or call their underlying C APIs directly, which is more code, written in a less familiar form, for the same result. When PowerShell's own commands fall short, all of .NET is one line away. The file hashing uses `FileStream` with a 4 MB buffer, because `Get-FileHash` reads 4 KB at a time, which crawls on a network share. The one-run-per-working-folder lock is a named `Mutex`.

**You can read it before you run it.** The script runs elevated and rewrites Windows images, so being able to check what it does matters more than usual. A release is one plain-text `.ps1` beside a launcher `.bat`, with a published SHA-256 for each, and the [build record](reference.md#the-build-record-on-the-iso) on every ISO carries a copy of the exact script that built it. A compiled program would ask for trust instead. A script just has to be opened. It also reads naturally to the people most likely to run it: Windows administrators already know PowerShell, so they can follow a log back to the code, adjust a run or send a fix without learning a new language first.

**What it costs.** PowerShell has no compiler to catch mistakes before a run, so the repository leans on PSScriptAnalyzer and on Pester tests that lift functions out of the script and run them on their own, under both Windows PowerShell 5.1 and PowerShell 7. Targeting 5.1 also rules out newer syntax, and the two versions differ in ways that only show up when a script runs under both, which is why every change is tested under both. Some of its behavior is genuinely surprising. For example, PowerShell's own exit event never fires for a script started with `-File`, which is why the [Defender exclusion](usage.md#how-the-defender-exclusion-works) is removed by a small watcher process instead. And a single file several thousand lines long is hard to edit, so the code lives in `src\` as numbered files and `tools\Build-Script.ps1` joins them into the one script that ships.

None of those costs outweigh what a native, preinstalled and readable script gets you for a tool whose whole job is to drive Windows' own servicing tools on Windows.

## How This Was Built

Most of the code here was written with an AI model. That is worth saying plainly rather than leaving it to be guessed at, because it changes the questions a reader should ask.

What it does not mean is that it was left to run on its own. Every line was reviewed and every path was tested by hand on real media, by someone with twenty years in Windows IT who was writing PowerShell long before any of this was available. No autopilot, no accepting a diff because it looked plausible, and nothing shipped that had not actually been run.

The design is mine. Even on the strongest models available, the concepts and the methods came first, from experience, and the model wrote against them. That distinction turned out to be the whole difference. Handed a goal and left to work out the approach, the models I tried stalled, went in circles or produced something confidently wrong. Handed a decided approach, they were genuinely quick at turning it into working code.

The parts of this script that matter most are the ones that came from knowing the terrain rather than from a model:

- The already-patched check is **deliberately asymmetric** and fails open, because a wrong skip silently ships an unpatched ISO. A model optimising for a clean-looking implementation trusts the WIM header and moves on.
- `Test-RebuildNeeded` runs **before** extraction, since a check that costs an hour of extraction is not a check worth having on a schedule.
- Monthly scheduled triggers are registered through exported XML, because the obvious `Register-ScheduledTask -Trigger` route returns `0x80070057` on client Windows no matter what you set.
- Windows PowerShell 5.1 is the target throughout, which rules out a long list of syntax and a few overloads that look correct and refuse to bind.

None of those came out of a prompt. They came out of having been bitten before, and the reason they are written down here is so the next person does not have to be.

## Offline Servicing and Hot-Patch Eligibility

Windows 11 25H2 Enterprise supports hot-patching through Intune or Azure Arc on a quarterly cadence. January, April, July and October are planned as full cumulative update baselines, and Microsoft adds extra ones when a security issue calls for it, as it did in June and September 2026. The other months receive lightweight in-memory hot patches that do not rewrite image files on disk.

Hotpatch updates cannot be applied offline via DISM at all. A regular cumulative update replaces binaries on disk, which is exactly what DISM's offline package injection does. A hotpatch instead modifies already-loaded code in the running kernel's address space and has no files to swap into a WIM image, so there is nothing for DISM to inject. The intended workflow is to offline-service the ISO with the baseline CU using `-BaselineOnly`, deploy the image, enroll the device in Intune or Azure Arc hotpatch policy, and let Windows Update deliver the in-quarter hotpatches to the live system at runtime.

When this tool integrates the Latest Cumulative Update offline with DISM, the WIM is updated by direct package injection rather than through the online Windows Update Agent and CBS stack that a running system uses. The CBS state the hot-patch subsystem reads to confirm baseline eligibility is built up by that online stack during a normal update, and offline servicing does not replicate it fully.

If the integrated LCU is a non-baseline (in-quarter) update, the resulting image may not carry the CBS metadata the hot-patch system expects. The symptom is that hot patches fail to apply and the machine waits until the next baseline month before hot-patching resumes.

For environments where hot-patch eligibility is a hard requirement, two postures are reliable:

- **Service against a known baseline CU.** Build against the latest baseline on [Microsoft's hotpatch calendar](https://support.microsoft.com/en-us/servicing/os/hotpatch/windows-11/2025/release-notes-for-hotpatch-on-windows-11-enterprise-version-25h2). The resulting image starts at baseline level and is eligible for hot patches in the months that follow.
- **Deploy a lightly-patched image and patch online first.** Build the ISO against any available LCU, deploy the machine, and let Windows Update apply the current LCU through the normal online stack before enrolling the device in Intune hot-patch policy. This guarantees that CBS state is established the way Microsoft's hot-patch stack expects.

The script also provides a `-BaselineOnly` switch for automating the first posture. When set, it reads the latest baseline KB from Microsoft's hotpatch calendar and fetches that package from the Update Catalog, so a build in November still gets October's baseline, whatever patch level the source ISO started from. The calendar has to decide because the catalog cannot: baselines carry ordinary cumulative update titles, and hotpatch packages do not appear in its search results. A later out-of-band update is passed over too, because it is not the baseline.

If the calendar cannot be read, is out of date, or names a KB the catalog does not have for this release, the run warns and falls back to the newest security update from January, April, July or October. That can miss a baseline Microsoft added outside those months. If there is no such update either, the image keeps the source ISO's patch level.

This is a known tradeoff in offline servicing, not a defect in this tool.

[← Back to README](../README.md)
