# GENERATED FILE. Edit the files in src\ and run tools\Build-Script.ps1, because changes made here are overwritten.
# Windows ISO Updater
# Version: 2026.12.10.14   (date-based, stamped automatically by tools\Update-Version.ps1 on commit)
#
#region Script overview
# This script builds a fully up-to-date ("slipstreamed") Windows 11, Windows 10 or Windows Server
# 2016-2025 installation ISO.
# It takes an official Microsoft ISO, downloads the latest cumulative update(s) from the Microsoft Update
# Catalog, integrates those updates directly into the Windows images inside the ISO, and then recompiles a
# brand-new, bootable ISO that already contains this month's patches.
#
# Building patched media means a fresh install (or in-place upgrade) starts already updated, instead of
# spending an hour downloading and installing the same cumulative update after Setup finishes.
#
# It performs the following actions:
#   1. Takes the ISO from you: -IsoPath, or any ISO already sitting in the download folder. Nothing is
#      downloaded automatically unless you ask for it, because Microsoft rate-limits and can temporarily
#      block IPs that make repeated ISO requests, which makes an automatic download the least dependable
#      part of a run. -UseFido opts into fetching the matching official Microsoft ISO with the community
#      "Fido" helper (which queries Microsoft's own software-download servers), retrying blocked link
#      requests with a backoff (-FidoRetryCount). -UseMct instead opens Microsoft's Media Creation Tool,
#      which talks to different servers but has no headless mode, so you click through its last few pages
#      yourself. Either way Windows Server media has to be supplied by hand, because neither source
#      serves it. Server versus client is worked out from the image, so no switch announces it.
#   2. Extracts the ISO to a writable working folder.
#   3. Detects the Windows feature-update (e.g. 25H2) and architecture from the image, then downloads the
#      latest combined Servicing Stack + Cumulative Update (LCU) - and the .NET cumulative update
#      (on by default, disable with -SkipDotNet) - from the Microsoft Update Catalog. The optional
#      preview updates released late in the month are passed over unless -IncludePreview says otherwise.
#      You may instead point at your own .msu/.cab files with -UpdatePath.
#   4. Integrates the update(s) offline with DISM into install.wim (by default the other editions are
#      dropped and only the kept ones are serviced - on client media Enterprise, Pro and Home, whichever
#      of them the media carries, or on Server media the most upgradeable one, Standard over Datacenter -
#      so use -KeepAllEditions or -KeepEditions to change this), boot.wim (Windows Setup / WinPE), and
#      winre.wim (recovery), which gets the Safe OS Dynamic Update rather than the cumulative update and
#      is then re-exported so it stays small enough for the recovery partition (disable with -SkipWinRE).
#      -DriverPath also injects a folder of .inf driver packages into
#      every serviced edition and into boot.wim index 2, so Setup itself can see the hardware.
#   5. Refreshes the loose Setup files on the media: first applies the Setup Dynamic Update to the
#      sources folder (on by default, disable with -SkipSetupDU), then overwrites sources\setup.exe,
#      sources\setuphost.exe and the boot managers from the serviced boot.wim - Windows Setup fails if
#      those binaries don't match the version inside boot.wim - then cleans up the component store
#      (/StartComponentCleanup /ResetBase) and re-exports install.wim to shrink it.
#   6. Recompiles a new bootable ISO with oscdimg (downloaded from Microsoft if not already installed
#      with the Windows ADK), preserving both the BIOS and
#      UEFI boot sectors so the new ISO boots on legacy and modern PCs alike. An answer file supplied with
#      -UnattendPath is placed at the root of the media as autounattend.xml, which Windows Setup reads
#      automatically when the ISO is booted, and -ExtraFilesPath copies a folder of your own files onto
#      the media, reporting anything it replaces. A \WISO-Build folder is also written onto the media (turn it
#      off with -SkipTattoo) recording what the ISO was made from, which updates applied or failed, what
#      was kept and stripped, who built it and when, plus a copy of the script that built it.
#      -AnonymousTattoo leaves the machine, user and local paths out of it, for media handed to others.
#   7. Records a "stamp" of the finished build (the source ISO's hash, the updates that went in, the
#      parameters used and the ISO that came out) and keeps a history of them. The next run compares
#      itself with that stamp first and exits in a minute or two when nothing has changed, which is what
#      makes it safe to run this from a scheduled task - see -Scheduled and -RegisterScheduledTask.
#      -AutoClean then prunes the update packages and generated ISOs that earlier builds left behind.
#
# This is disk- and time-intensive: with the default parameters a full run normally takes an hour or two.
# It needs a lot of free space (the download, the extracted media, the mounted image, and the exported
# image all coexist) and DISM servicing/cleanup can take a long time.
# Nothing on the running machine is changed - all servicing happens against files in the working folder.
# -------------------------------------------------
# How to Run .PS1 Script with PowerShell:
# NOTE: It is recommended to use the "Run-Windows-ISO-Updater.bat" to invoke this script. However, you can run the .PS1 directly if needed.
# 1.  Open PowerShell as an Administrator: Right-click your Start Menu and select "Terminal (Admin)".
# 2.  Enable Script Execution for this window only (if needed): Set-ExecutionPolicy Bypass -Scope Process -Force
# 3.  Run the Script from that window: .\Windows-ISO-Updater.ps1
# -------------------------------------------------
#endregion

#region Parameters
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'TaskPassword',
    Justification = 'Register-ScheduledTask -Password requires [string]. The value is excluded from all command-line surfaces and logs by design.')]
param(
    [Parameter(HelpMessage = 'Runs the script without any confirmation prompts')]
    [switch]$Unattended,

    [Parameter(HelpMessage = 'Path to an existing Windows ISO to update instead of downloading one from Microsoft. May also be a folder, in which case the most recently modified .iso over 3 GB directly inside it is used by default (the search is not recursive); see -UseLargestIso to pick by size instead')]
    [string]$IsoPath,

    [Parameter(HelpMessage = 'When -IsoPath (or the download folder) is a directory holding more than one .iso, pick the largest .iso over 3 GB instead of the most recently modified one')]
    [switch]$UseLargestIso,

    [Parameter(HelpMessage = 'Windows version to download when no ISO is supplied: 10 or 11. Defaults to 11. Once an ISO is mounted, catalog searches use the version the image itself reports, not this parameter, so it does not need to match -IsoPath media')]
    [ValidateSet('10', '11')]
    [string]$WindowsVersion = '11',

    [Parameter(HelpMessage = 'Deprecated and no longer needed. Server media (2016 through 2025) is detected from the image itself, so pointing -IsoPath at a Server ISO or dropping one into the download folder is enough, and -WindowsVersion, -Release and -Language are ignored once it is detected. Still accepted so existing scheduled tasks and wrapper scripts keep running, and before any ISO is in hand it is treated as a hint that no client ISO should be downloaded')]
    [switch]$Server,

    [Parameter(HelpMessage = 'Fido release to request (e.g. 25H2, 24H2) or "Latest". Defaults to Latest')]
    [string]$Release = 'Latest',

    [Parameter(HelpMessage = 'ISO language as named by Microsoft/Fido (e.g. English, "English International"). Defaults to English')]
    [string]$Language = 'English',

    [Parameter(HelpMessage = 'Which edition inside install.wim to service: "All" (default) or an edition name like "Windows 11 Pro"')]
    [string]$Edition = 'All',

    [Parameter(HelpMessage = 'Editions to KEEP in the final ISO, removing the rest to slim it down. Accepts edition names like "Windows 11 Pro" (partial matches allowed) or index numbers, comma-separated. Overrides the default of keeping Enterprise, Pro and Home')]
    [string[]]$KeepEditions,

    [Parameter(HelpMessage = 'Keep every edition in the final ISO. By default only some are kept to speed up servicing and shrink the ISO: on client media Enterprise, Pro and Home, whichever of them the media carries, or on Server media the most upgradeable one (Standard over Datacenter, since Standard can be upgraded in place but Datacenter cannot be downgraded)')]
    [switch]$KeepAllEditions,

    [Parameter(HelpMessage = 'Only list the editions/indexes inside the ISO''s install.wim and exit (does not download updates or build anything). Useful for choosing -Edition/-KeepEditions values')]
    [switch]$ListEditions,

    [Parameter(HelpMessage = 'Folder containing your own .msu/.cab update packages to integrate instead of fetching from the Microsoft Update Catalog')]
    [string]$UpdatePath,

    [Parameter(HelpMessage = 'Skip downloading and integrating the latest .NET cumulative update. The .NET update is included by default, so use this switch to leave it out')]
    [switch]$SkipDotNet,

    [Parameter(HelpMessage = 'Skip the Setup Dynamic Update that refreshes the loose Windows Setup files on the media. It is included by default, and without it the Windows 11 24H2+ Setup engine can fail with "Windows 11 installation has failed"')]
    [switch]$SkipSetupDU,

    [Parameter(HelpMessage = 'Skip servicing the recovery image (winre.wim). It is serviced by default with the Safe OS Dynamic Update, then cleaned and re-exported so it does not grow. Without it a deployed machine keeps whatever recovery environment the source media shipped, which Windows only replaces on some rollup updates')]
    [switch]$SkipWinRE,

    [Parameter(HelpMessage = 'Deprecated and ignored. Recovery image servicing is on by default now, so use -SkipWinRE to turn it off. Accepted so existing scheduled tasks and wrapper scripts that still pass it keep running')]
    [switch]$ServiceWinRE,

    [Parameter(HelpMessage = 'Integrate the latest hotpatch baseline named by Microsoft''s hotpatch calendar rather than the newest cumulative update. If the calendar cannot be read, the newest security update from January, April, July or October is used with a warning. Use only for Windows 11 Enterprise 25H2 media enrolled in Intune or Azure Arc hotpatch.')]
    [switch]$BaselineOnly,

    [Parameter(HelpMessage = 'Allow the optional preview updates Microsoft publishes late in the month (titled "... Preview of Monthly Quality Rollup" or "Cumulative Update Preview") to be selected. They are excluded by default because they are next month''s fixes released early for testing, so they carry a higher build than anything Windows Update will offer the finished media. Useful for validating a coming update, not for production media')]
    [switch]$IncludePreview,

    [Parameter(HelpMessage = 'Turn off the offline update cap, so media whose release has entered Extended Security Updates (Windows 10 after October 2025, Windows 10 LTSB 2016 after October 2026, and each Windows Server release once its support ends) gets the catalog''s newest cumulative update instead of the last one before ESU. WARNING: this will likely break the build. ESU updates refuse to install on an offline image, so DISM fails on the update and that edition ships without it. The script has no workaround for ESU updates offline')]
    [switch]$IgnoreOfflineUpdateCap,

    [Parameter(HelpMessage = 'Mount the image read-only and read its real patch level from the registry before deciding whether the cumulative update is needed. By default the build recorded in the WIM header is trusted, which is instant but is wrong on some media (UUP-built and Media Creation Tool images can report an old revision while being fully patched, or the reverse). Costs a few minutes')]
    [switch]$VerifyPatchLevel,

    [Parameter(HelpMessage = 'Integrate every update even when the image already carries the latest cumulative update. By default media that is already current is left exactly as Microsoft shipped it, with no .NET update, Dynamic Update or boot.wim servicing. The build stamp still applies, so this rebuilds once and then only when something changes. WARNING: enabling this may leave the Setup binaries on the media mismatched with the ones inside boot.wim, which can stop Windows 11 Setup Dynamic Update from completing when imaging a computer with Windows 11')]
    [switch]$ReapplyUpdates,

    [Parameter(HelpMessage = 'Skip integrating updates entirely and simply extract and recompile the ISO (useful for testing the build pipeline)')]
    [switch]$SkipUpdates,

    [Parameter(HelpMessage = 'Extract and recompile the ISO without applying any updates, drivers, or WIM servicing. Combine with -UnattendPath or -ExtraFilesPath to inject files into the extracted layout before it is repacked.')]
    [switch]$SkipServicing,

    [Parameter(HelpMessage = 'Export the finished image as install.esd (LZMS "recovery" compression) instead of install.wim. Typically 25-40% smaller, which can bring the image under the 4 GB FAT32 limit for UEFI USB sticks, but the export is slow and the finished media cannot be serviced again without converting it back')]
    [switch]$CompressEsd,

    [Parameter(HelpMessage = 'Use Fast WIM compression instead of Max when exporting install.wim, boot.wim, or converting install.esd. Builds faster with a slightly larger output WIM. Has no effect when -CompressEsd is active.')]
    [switch]$FastCompression,

    [Parameter(HelpMessage = 'Exclude the folders DISM works in (ISO, Mount, WinREMount, BuildCheck and WinRECache under the working folder) from Microsoft Defender real-time scanning while the build runs, which speeds up every DISM step. The exclusions are removed when the run ends, however it ends, and any that were already there are left alone. Downloads and the finished ISO are still scanned')]
    [switch]$ExcludeWorkPathFromDefender,

    [Parameter(HelpMessage = 'Path to an unattended answer file to place on the finished ISO as \autounattend.xml, so Windows Setup runs without prompting')]
    [string]$UnattendPath,

    [Parameter(HelpMessage = 'Folder of driver packages (.inf and their .sys/.cat files) to inject into the images. Searched recursively. Every serviced edition of install.wim gets them, and so does boot.wim index 2, so Windows Setup itself can see storage controllers and network adapters the media has no driver for')]
    [string]$DriverPath,

    [Parameter(HelpMessage = 'Inject drivers even when they are unsigned or signed by a certificate the image does not trust. Off by default. 64-bit Windows refuses to load an unsigned driver at boot unless test signing is enabled, so this is only useful for drivers whose certificate is added separately')]
    [switch]$AllowUnsignedDrivers,

    [Parameter(HelpMessage = 'Folder whose contents are copied onto the root of the finished ISO, keeping the folder structure. Files that land on top of something the media already has are reported individually')]
    [string]$ExtraFilesPath,

    [Parameter(HelpMessage = 'Do not tattoo the finished ISO. By default a \WISO-Build folder is added to the media recording what this build was made from, which updates applied or failed, what was kept and stripped, who built it and when, plus a copy of the script that made it')]
    [switch]$SkipTattoo,

    [Parameter(HelpMessage = 'Leave the build machine name, user name, script path, command line and log path out of the \WISO-Build record, and reduce the -DriverPath, -ExtraFilesPath and -UpdatePath folders to their last component. Use it for media you hand to other people')]
    [switch]$AnonymousTattoo,

    [Parameter(HelpMessage = 'Directory to download the ISO/updates into. Defaults to a Downloads folder inside the working folder. Needs several GB free')]
    [string]$DownloadPath,

    [Parameter(HelpMessage = 'Working folder used to extract and service the media. Must be on a fast drive with lots of free space. Defaults to <SystemDrive>\WISO-Work')]
    [string]$WorkPath,

    [Parameter(HelpMessage = 'Where to write the recompiled ISO. Give it a full file path to name the ISO yourself, or a folder to keep the generated name and only change where it lands. Defaults to the Output folder under the working folder')]
    [string]$OutputIsoPath,

    [Parameter(HelpMessage = 'Text to prepend to the auto-generated ISO file name (e.g. "Company-" produces Company-Win11_Pro_x64_....iso). Has no effect when -OutputIsoPath is a full file path')]
    [string]$IsoNamePrefix,

    [Parameter(HelpMessage = 'Text to append to the auto-generated ISO file name base, before the .iso extension (e.g. "-Unattended" produces Win11_Pro_x64_...-Unattended.iso). Has no effect when -OutputIsoPath is a full file path')]
    [string]$IsoNameSuffix,

    [Parameter(HelpMessage = 'Volume label written into the finished ISO, which is what File Explorer shows and what Rufus and Ventoy copy onto the USB stick. Defaults to a label describing the contents, such as WIN11_ENTPRO_X64_26100_4652. Maximum 32 characters, no spaces')]
    [ValidatePattern('^[A-Za-z0-9._-]{1,32}$')]
    [string]$VolumeLabel,

    [Parameter(HelpMessage = 'Also build a small recovery ISO that boots straight into the Windows Recovery Environment (Startup Repair, System Restore, Uninstall Updates, Command Prompt), using the recovery image from the serviced install.wim. Give it a full file path, or a folder to keep the generated name. It carries only the boot files and the recovery image, never the answer file or the -ExtraFilesPath content. -AutoClean keeps the newest -KeepIsoCount generated recovery ISOs in that folder, counted separately from the installation ISOs')]
    [string]$RecoveryIsoPath,

    [Parameter(HelpMessage = 'Build only the recovery ISO and stop. The source ISO is read in place rather than extracted, install.wim is never serviced, and only the Safe OS Dynamic Update is downloaded, so it takes minutes rather than hours. Written to -RecoveryIsoPath, or to the Output folder under the working folder when that is not given. Keeps no build stamps, so every run builds a fresh one')]
    [switch]$RecoveryIsoOnly,

    [Parameter(HelpMessage = 'Full path to oscdimg.exe if the Windows ADK is installed in a non-standard location')]
    [string]$OscdimgPath,

    [Parameter(HelpMessage = 'If oscdimg.exe (Windows ADK Deployment Tools) is not found, download and silently install it from Microsoft')]
    [switch]$InstallAdk,

    [Parameter(HelpMessage = 'Skip the standalone oscdimg.exe download from the Microsoft symbol server and require the Windows ADK instead')]
    [switch]$SkipOscdimgDownload,

    [Parameter(HelpMessage = 'Download the ISO with the Fido helper when you have not supplied one. Off by default, because Microsoft blocks the download-link requests Fido makes often enough that passing your own ISO with -IsoPath is the more reliable way to run this')]
    [switch]$UseFido,

    [Parameter(HelpMessage = 'Override the URL used to fetch the Fido download helper')]
    [string]$FidoUrl = 'https://github.com/pbatard/Fido/raw/266084e3765ab8bf96767bd55c51b0ee70934551/Fido.ps1',

    [Parameter(HelpMessage = 'Expected SHA-256 of the downloaded Fido.ps1. Defaults to the pinned version. Pass an empty string to skip the hash check (needed if you override -FidoUrl without giving the new hash)')]
    [string]$FidoSha256 = '89A26B4A8BE2721E610BA3F563EC44024E6CF7975938EE5B61D624D2BFBF4643',

    [Parameter(HelpMessage = 'How many extra attempts to make if Fido cannot resolve a download link (Microsoft''s anti-bot check often clears on a later attempt). Defaults to 2')]
    [ValidateRange(0, 10)]
    [int]$FidoRetryCount = 2,

    [Parameter(HelpMessage = 'Get the ISO with Microsoft''s Media Creation Tool instead of supplying one yourself or using -UseFido. MCT cannot run headless, so you click through its wizard and save the ISO into the download folder')]
    [switch]$UseMct,

    [Parameter(HelpMessage = 'Override the URL used to download the Media Creation Tool')]
    [string]$MctUrl,

    [Parameter(HelpMessage = 'Edition passed to the Media Creation Tool''s /MediaEdition switch (e.g. Professional, Enterprise, Education). Only used with -MctPreselect, and it makes MCT ask for a product key')]
    [string]$MctEdition,

    [Parameter(HelpMessage = 'Launch the Media Creation Tool with the architecture/language/edition switches pre-filled. Off by default because driving MCT that way makes it demand a product key')]
    [switch]$MctPreselect,

    [Parameter(HelpMessage = 'Language code passed to the Media Creation Tool''s /MediaLangCode switch (e.g. en-US). Derived from -Language when not set')]
    [string]$MctLangCode,

    [Parameter(HelpMessage = 'Override the URL used to download the Windows ADK setup bootstrapper (Deployment Tools)')]
    [string]$AdkSetupUrl = 'https://go.microsoft.com/fwlink/?linkid=2289980',

    [Parameter(HelpMessage = 'Override the Microsoft symbol server URL used to download a standalone oscdimg.exe')]
    [string]$OscdimgUrl = 'https://msdl.microsoft.com/download/symbols/oscdimg.exe/688CABB065000/oscdimg.exe',

    [Parameter(HelpMessage = 'Expected SHA-256 of the downloaded oscdimg.exe. Pass an empty string to skip the hash check (needed if you override -OscdimgUrl)')]
    [string]$OscdimgSha256 = '2000160B2C5044691B2F9A0AC308E5207F273D4880A572457AF16D05886BA861',

    [Parameter(HelpMessage = 'Directory to write log files to. Defaults to a "Logs" folder inside the working folder, so everything the script writes stays in one place')]
    [string]$LogPath,

    [Parameter(HelpMessage = 'Directory to keep the build stamps in (the JSON record of what each finished build contained). Defaults to a "Stamps" folder inside the working folder')]
    [string]$StampPath,

    [Parameter(HelpMessage = 'How many past stamps to keep in the stamp history folder. Defaults to 30')]
    [ValidateRange(1, 1000)]
    [int]$StampHistoryCount = 30,

    [Parameter(HelpMessage = 'Run as a scheduled/unattended job: no prompts, no "press enter to exit", and the whole build is skipped when the last stamp shows that nothing has changed')]
    [switch]$Scheduled,

    [Parameter(HelpMessage = 'Rebuild even when the stamp says nothing has changed since the last build')]
    [switch]$Force,

    [Parameter(HelpMessage = 'Do not rebuild just because the ISO from the last build is no longer where it was written, for example when it is moved to a share or deleted after it was copied somewhere else. A changed source ISO, parameter or update still triggers a rebuild')]
    [switch]$IgnoreMissingIso,

    [Parameter(HelpMessage = 'Only report whether a rebuild is needed and exit without building anything. Exit code 0 = nothing to do, 10 = a rebuild is needed')]
    [switch]$CheckOnly,

    [Parameter(HelpMessage = 'Ignore the stamps completely: do not read one to skip the run, and do not write one at the end')]
    [switch]$NoStamp,

    [Parameter(HelpMessage = 'After a successful build, delete the update packages this script downloaded for previous builds and all but the newest generated ISOs')]
    [switch]$AutoClean,

    [Parameter(HelpMessage = 'Strip servicing residue from each image before committing it: DISM logs, temp files, and leftovers such as $Recycle.Bin that clean Microsoft media never contains. Off by default, so the images are committed exactly as DISM left them. Not everything that looks like leftover state is, some of it is there by design, so test an ISO built with this switch by installing from it once before you deploy from it')]
    [switch]$StripImageResidue,

    [Parameter(HelpMessage = 'How many generated ISOs -AutoClean keeps (newest first). Defaults to 3')]
    [ValidateRange(1, 100)]
    [int]$KeepIsoCount = 3,

    [Parameter(HelpMessage = 'Create (or update) a scheduled task that runs this script with the other parameters you passed, then exit without building')]
    [switch]$RegisterScheduledTask,

    [Parameter(HelpMessage = 'Delete the scheduled task named by -TaskName, then exit')]
    [switch]$UnregisterScheduledTask,

    [Parameter(HelpMessage = 'How often the registered task runs: Hourly, Daily, Weekly, Monthly or PatchTuesday. Defaults to Monthly. PatchTuesday runs on the second Tuesday of every month, half an hour after Microsoft publishes that month''s updates')]
    [ValidateSet('Hourly', 'Daily', 'Weekly', 'Monthly', 'PatchTuesday')]
    [string]$Schedule = 'Monthly',

    [Parameter(HelpMessage = 'Time of day the registered task starts, as HH:mm (24-hour). Defaults to 03:00, or for -Schedule PatchTuesday to whatever 10:30 Pacific (DST included) is in this machine''s time zone')]
    [ValidatePattern('^\d{1,2}:\d{2}$')]
    [string]$ScheduleTime = '03:00',

    [Parameter(HelpMessage = 'Which day the registered task runs: a weekday name for -Schedule Weekly (default Sunday), or a day number 1-31 for -Schedule Monthly (default 15, a few days after Patch Tuesday). Ignored by -Schedule PatchTuesday, which picks the day itself')]
    [string]$ScheduleDay,

    [Parameter(HelpMessage = 'Name of the scheduled task to create or delete. Defaults to "Windows ISO Updater"')]
    [string]$TaskName = 'Windows ISO Updater',

    [Parameter(HelpMessage = 'Username of the account to run the scheduled task as (e.g. DOMAIN\SvcAccount). Defaults to SYSTEM when omitted.')]
    [string]$TaskUsername,

    [Parameter(HelpMessage = 'Password for the TaskUsername account. Never stored in the task action arguments or written to logs.')]
    [string]$TaskPassword,

    [Parameter(HelpMessage = 'Path to a JSON profile holding build settings, named after these parameters, so a build can be repeated without a long command line. Anything also passed on the command line wins. Relative paths inside it are relative to the profile. Task registration, one-off actions such as -CheckOnly and passwords cannot go in a profile')]
    [string]$ConfigPath,

    [Parameter(HelpMessage = 'Ask for the -TaskUsername password at startup without echoing it. Added automatically when the script relaunches itself elevated, so the password never appears on a command line')]
    [switch]$PromptTaskPassword,

    [switch]$SkipInteractive, # Skips the interactive confirmation prompt

    [Parameter(HelpMessage = 'Skip checking GitHub for a newer release of this script at startup. The check waits a few seconds at most, and when GitHub cannot be reached it is noted only in the log')]
    [switch]$SkipVersionCheck
)
#endregion

#region Startup checks and elevation
# Remembered here because inside a function $PSBoundParameters/$MyInvocation describe that function, not
# the script - and the scheduled-task registration has to reproduce this exact command line.
$script:ScriptBoundParameters = $PSBoundParameters
$script:ScriptPath = $PSCommandPath

# Kept in step with the header comment by tools\Update-Version.ps1, and shown in the log and recorded in
# the build stamp so a finished ISO can be traced back to the exact script that built it.
$ScriptVersion = '2026.12.10.14'

# A scheduled run has nobody to answer a prompt.
if ($Scheduled) {
    $Unattended = $true
    $SkipInteractive = $true
}

# Verify this is running on Windows. $IsWindows only exists on PowerShell 6+, where it is the reliable
# test. Windows PowerShell 5.1 is Windows-only, so its absence is itself the answer. This has to come
# before anything that touches CIM, DISM or the registry, all of which are Windows-only.
if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
    Write-Host "This script must be run on Windows. You are currently running $($PSVersionTable.OS)." -ForegroundColor Red
    Write-Host "It relies on Windows-only components (DISM, CIM/WMI and the Windows ADK) to service the image." -ForegroundColor Red
    Start-Sleep -Seconds 10
    exit 1
}

# Verify this is running on PowerShell 5 or higher
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-Host "This script requires PowerShell 5.0 or higher. You are currently running $($PSVersionTable.PSVersion)." -ForegroundColor Red
    Write-Host "Please update your PowerShell version to proceed." -ForegroundColor Red
    Start-Sleep -Seconds 10
    exit 1
}

# Started from a PowerShell 7 terminal by way of cmd.exe (the .bat), Windows PowerShell inherits PowerShell 7's
# module folders. pwsh only cleans them out for a powershell.exe it starts itself. Listed first, they make 5.1 try
# PowerShell 7's own Microsoft.PowerShell.Utility and similar, which cannot load here, so commands such as
# Get-FileHash vanish. Must come before the first command that is loaded on demand.
if ($PSVersionTable.PSEdition -eq 'Desktop' -and $env:PSModulePath) {
    $env:PSModulePath = (@($env:PSModulePath -split ';') |
            Where-Object { $_ -and $_ -notmatch '(?i)\\PowerShell\\(\d+(\.\d+)*(-preview)?\\)?Modules\\?$' }) -join ';'
}

# Verify you are running on Windows 10 (or Windows Server 2016) or higher
$OsInfo = Get-CimInstance -Class Win32_OperatingSystem
if ([int]($OsInfo).BuildNumber -lt 10240) {
    Write-Host "This script is designed for Windows 10 or higher. You are running $($OsInfo.Caption) (Build $($OsInfo.BuildNumber))." -ForegroundColor Red
    Write-Host "Running on an unsupported OS may have unintended consequences." -ForegroundColor Yellow
    Write-Host "The script will exit in 10 seconds." -ForegroundColor Red
    Start-Sleep -Seconds 10
    exit 1
}

$PathParameters = @('IsoPath', 'UpdatePath', 'UnattendPath', 'DriverPath', 'ExtraFilesPath', 'DownloadPath', 'WorkPath', 'OutputIsoPath', 'RecoveryIsoPath', 'OscdimgPath', 'LogPath', 'StampPath')

# Reads a JSON profile into parameter names and values. It lives here rather than with the other functions
# because a profile can change what the elevation check below does, and functions are not defined until later.
# A profile describes a build, so task registration and one-off actions stay on the command line, and a file
# on disk is no place for a password. Names starting with _ or $ are ignored, which allows comments and $schema.
function Read-ConfigFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Parameters,
        [string[]]$PathParameter
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "The profile '$Path' was not found." }
    try { $Json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "The profile '$Path' is not valid JSON: $($_.Exception.Message)" }
    if ($Json -isnot [System.Management.Automation.PSCustomObject]) { throw "The profile '$Path' must be a JSON object of parameter names and values." }

    $CommandLineOnly = @('ConfigPath', 'TaskPassword', 'PromptTaskPassword', 'TaskUsername', 'TaskName', 'RegisterScheduledTask', 'UnregisterScheduledTask',
        'Schedule', 'ScheduleTime', 'ScheduleDay', 'Scheduled', 'CheckOnly', 'ListEditions', 'Force')
    $CommonParameters = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
    $ProfileFolder = Split-Path -Parent $Path

    $Values = [ordered]@{}
    foreach ($Property in $Json.PSObject.Properties) {
        $Key = $Property.Name
        if ($Key -match '^[_$]') { continue }
        if ($CommandLineOnly -contains $Key) { throw "'$Key' in '$Path' cannot be set in a profile. Pass -$Key on the command line." }
        if (-not $Parameters.ContainsKey($Key) -or $CommonParameters -contains $Key) { throw "'$Key' in '$Path' is not a parameter of this script." }

        $Name = $Parameters[$Key].Name
        $Type = $Parameters[$Key].ParameterType
        $Value = $Property.Value
        if ($null -eq $Value) { continue }

        if ($Type -eq [switch]) {
            if ($Value -isnot [bool]) { throw "'$Name' in '$Path' must be true or false." }
            $Value = [switch]$Value
        }
        elseif ($Type -eq [string[]]) {
            if (@($Value | Where-Object { $_ -isnot [string] -and $_ -isnot [int] }).Count -gt 0) { throw "'$Name' in '$Path' must be a string or a list of strings." }
            $Value = [string[]]@($Value)
        }
        elseif (($Value -is [array]) -or ($Value -is [System.Management.Automation.PSCustomObject]) -or ($Value -is [bool])) {
            throw "'$Name' in '$Path' must be a single value."
        }
        elseif ($Value -is [string] -and $Value -and $PathParameter -contains $Name -and -not [System.IO.Path]::IsPathRooted($Value)) {
            $Value = [System.IO.Path]::GetFullPath((Join-Path -Path $ProfileFolder -ChildPath $Value))
        }
        $Values[$Name] = $Value
    }
    return $Values
}

# What the profile set, kept apart from the bound parameters so the elevated relaunch and a registered task
# pass -ConfigPath and read the file again, which means later edits to the profile apply to them.
$script:ProfileValues = [ordered]@{}
if ($ConfigPath) {
    try {
        $ConfigPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigPath)
        $PSBoundParameters['ConfigPath'] = $ConfigPath
        $ProfileEntries = Read-ConfigFile -Path $ConfigPath -Parameters $MyInvocation.MyCommand.Parameters -PathParameter $PathParameters
        foreach ($ProfileName in @($ProfileEntries.Keys)) {
            if ($PSBoundParameters.ContainsKey($ProfileName)) { continue }
            # The parameter's validation attributes still apply to the variable, so a bad value fails here.
            try { Set-Variable -Name $ProfileName -Value $ProfileEntries[$ProfileName] -ErrorAction Stop }
            catch { throw "'$ProfileName' in '$ConfigPath' has a value this script does not accept: $($_.Exception.Message)" }
            $script:ProfileValues[$ProfileName] = $ProfileEntries[$ProfileName]
        }
    }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
}

# Self-elevate the script if required
if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] 'Administrator')) {
    if ([int](Get-CimInstance -Class Win32_OperatingSystem | Select-Object -ExpandProperty BuildNumber) -ge 6000) {
        $ArgumentList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($MyInvocation.MyCommand.Path)`"")
        # Re-add any passed parameters. An elevated process starts in System32, so relative paths are made absolute.
        foreach ($Parameter in $PSBoundParameters.Keys) {
            if ($Parameter -eq 'TaskPassword') { continue }
            $Value = $PSBoundParameters[$Parameter]
            if ($Value -is [switch]) {
                if ($Value.IsPresent) { $ArgumentList += "-$Parameter" }
            }
            else {
                if ($Value -and $PathParameters -contains $Parameter) {
                    $Value = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Value)
                }
                # -File cannot carry an array, and -KeepEditions splits a comma-separated string itself.
                # Backslashes before a quote are doubled so a path such as "D:\ISOs\" keeps its closing quote.
                $Text = (@($Value) -join ',') -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1'
                $ArgumentList += "-$Parameter"
                $ArgumentList += "`"$Text`""
            }
        }

        # The elevated process asks for the password itself, so it never sits on a command line.
        if ($PSBoundParameters.ContainsKey('TaskUsername') -and -not $Unattended -and -not $SkipInteractive -and -not $PromptTaskPassword) {
            $ArgumentList += '-PromptTaskPassword'
        }

        # Waiting hands the exit code back to the caller, which is how -CheckOnly reports its 0 or 10.
        try {
            # The same edition this run started in, so running from pwsh does not quietly switch to Windows PowerShell.
            $PsExe = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path -Path $PSHOME -ChildPath 'pwsh.exe' } else { Join-Path -Path $PSHOME -ChildPath 'powershell.exe' }
            $Elevated = Start-Process -FilePath $PsExe -Verb Runas -ArgumentList $ArgumentList -Wait -PassThru -ErrorAction Stop
            exit $Elevated.ExitCode
        }
        catch {
            Write-Host "Could not start the elevated session: $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
    }
}

if ($PromptTaskPassword -and -not $TaskPassword) {
    $SecurePassword = Read-Host "Password for $TaskUsername" -AsSecureString
    $PasswordPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecurePassword)
    try { $TaskPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($PasswordPointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($PasswordPointer) }
}

# Add a Window Title
# Kept so the title can name the current step and its progress in front of it (see Set-ConsoleTitle).
$script:BaseWindowTitle = "Windows ISO Updater - Running as Administrator - $env:COMPUTERNAME"
try { $Host.UI.RawUI.WindowTitle = $script:BaseWindowTitle } catch { }

#endregion

#region Resolve working folders
# Everything this script writes lives under the working folder, so a single -WorkPath moves the whole
# build (downloads, extracted media, DISM mount, logs) to another drive. These MUST be on a local, fixed
# disk: cloud-synced folders (Google Drive, OneDrive, Dropbox, etc.) turn files into on-demand
# placeholders and sync them in the background, which makes DISM unable to read the .msu/.wim reliably
# ("An error occurred applying the Unattend.xml file from the .msu package"). They also need lots of free
# space and, ideally, no spaces in the path (oscdimg's -bootdata dislikes spaces, so short paths are used
# to work around it regardless).
# Made absolute without requiring it to exist yet, so the drive checks further down see a qualifier even
# when a relative -WorkPath was passed.
$WorkRoot   = if ($WorkPath) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkPath) } else { Join-Path -Path $env:SystemDrive -ChildPath 'WISO-Work' }
$ExtractDir = Join-Path -Path $WorkRoot -ChildPath 'ISO'
$MountDir   = Join-Path -Path $WorkRoot -ChildPath 'Mount'
# Where the serviced recovery image waits between editions. Its own folder because it outlives the step
# that made it, unlike the re-export temporaries that come and go inside one, so it is one thing to delete.
$WinReCacheDir = Join-Path -Path $WorkRoot -ChildPath 'WinRECache'
# Where -RecoveryIsoPath keeps the recovery image between being copied out of install.wim and being packaged,
# which is most of the run because the installation ISO is built in between.
$RecoveryMediaDir = Join-Path -Path $WorkRoot -ChildPath 'RecoveryMedia'
# Where a standalone oscdimg.exe is cached if it has to be downloaded, so later runs reuse it.
$OscdimgLocalPath = Join-Path -Path $WorkRoot -ChildPath 'Tools\oscdimg.exe'
# Downloads and logs default under the work root - NOT the script folder, which may sit on a cloud-synced
# drive (this repo, for example, lives under a Google Drive "My Drive" path).
$DlDir      = if ($DownloadPath) { $DownloadPath } else { Join-Path -Path $WorkRoot -ChildPath 'Downloads' }
$LogDirWanted = if ($LogPath) { $LogPath } else { Join-Path -Path $WorkRoot -ChildPath 'Logs' }
# The finished ISO gets its own folder so it is never mistaken for a source ISO sitting in Downloads.
$FinishedIsoDir = Join-Path -Path $WorkRoot -ChildPath 'Output'
if ($OutputIsoPath) {
    # Absolute from the start, so the run header, the write check, the stamp and the tattoo all quote one path.
    $OutputIsoPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputIsoPath)
    $OutputIsFolder = $false
    try {
        $OutputIsFolder = ($OutputIsoPath -match '[\\/]$') -or
            -not [System.IO.Path]::GetExtension($OutputIsoPath) -or
            (Test-Path -LiteralPath $OutputIsoPath -PathType Container -ErrorAction Stop)
    }
    catch { }   # a malformed or unreachable path is reported properly by the output check further down
    # A folder is shorthand for "put it there under the generated name". Clearing the path is what hands the
    # naming back to the default, so nothing downstream needs a special case.
    if ($OutputIsFolder) {
        $FinishedIsoDir = $OutputIsoPath
        $OutputIsoPath  = $null
    }
}
# Read the same way as -OutputIsoPath, so a folder means "there, under the generated name".
$RecoveryIsoDir  = $null
$RecoveryIsoFile = $null
if ($RecoveryIsoPath) {
    $RecoveryIsoFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RecoveryIsoPath)
    $RecoveryIsFolder = $false
    try {
        $RecoveryIsFolder = ($RecoveryIsoFull -match '[\\/]$') -or
            -not [System.IO.Path]::GetExtension($RecoveryIsoFull) -or
            (Test-Path -LiteralPath $RecoveryIsoFull -PathType Container -ErrorAction Stop)
    }
    catch { }   # a malformed or unreachable path is reported properly by the output check further down
    if ($RecoveryIsFolder) {
        $RecoveryIsoDir = $RecoveryIsoFull
    }
    else {
        $RecoveryIsoFile = $RecoveryIsoFull
        $RecoveryIsoDir  = Split-Path -Path $RecoveryIsoFull -Parent
    }
}
elseif ($RecoveryIsoOnly) {
    $RecoveryIsoDir = $FinishedIsoDir
}
# oscdimg writes an ISO as hours of small writes, which a share cannot be trusted with, so a network
# destination is built here first and copied over as one sequential pass at the end.
$IsoStageDir = Join-Path -Path $WorkRoot -ChildPath 'OutputStaging'
# Stamps record what each finished build contained, so a scheduled run can tell whether building again
# would produce anything new. -StampPath moves them (e.g. onto a share, so several machines share state).
$StampRoot       = if ($StampPath) { $StampPath } else { Join-Path -Path $WorkRoot -ChildPath 'Stamps' }
$StampHistoryDir = Join-Path -Path $StampRoot -ChildPath 'History'
$StampFile       = Join-Path -Path $StampRoot -ChildPath 'last-build.json'
# A stamp is only written when a build succeeds, so hashes are kept here as well the moment they are read.
$HashCacheFile   = Join-Path -Path $StampRoot -ChildPath 'hash-cache.json'

#endregion

#region Confirm a new working folder
# A first run creates the working folder, which then holds tens of gigabytes. Someone running the script by hand
# is asked first, so it never lands on a drive they did not expect. Asked here, before the log folder inside it
# is created, and only when someone is there to answer: unattended, scheduled and -SkipInteractive runs create
# it as before. The helper functions are not defined yet, so this uses Write-Host directly.
if (-not $Unattended -and -not $SkipInteractive -and -not (Test-Path -LiteralPath $WorkRoot)) {
    Write-Host ''
    Write-Host 'Everything this tool downloads and builds goes in a working folder, which does not exist yet:' -ForegroundColor Cyan
    Write-Host "  $WorkRoot"
    try {
        $WorkDrive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($WorkRoot))
        Write-Host ('  A build needs about 50 GB there, and drive {0} has {1:N0} GB free.' -f $WorkDrive.Name.TrimEnd('\'), ($WorkDrive.AvailableFreeSpace / 1GB))
    }
    catch { }   # a drive that cannot be read is reported properly by the free space check later on
    Write-Host '  To use a different folder, cancel and run again with -WorkPath.'
    Write-Host ''
    $Confirm = Read-Host "Type 'Y' to create it and continue, or anything else to cancel"
    if ($Confirm -notin @('Y', 'y', 'Yes', 'yes')) {
        Write-Host 'Cancelled. Nothing was created.' -ForegroundColor Yellow
        exit 0
    }
    Write-Host ''
}

#endregion

#region Start Logging
# Create the log folder, falling back to the script folder if it cannot be used.
$LogDir = $PSScriptRoot
try {
    if (-not (Test-Path $LogDirWanted)) {
        New-Item -ItemType Directory -Path $LogDirWanted -Force -ErrorAction Stop | Out-Null
    }
    $LogDir = $LogDirWanted
}
catch {
    $script:LogDirProblem = "Could not use the log folder '$LogDirWanted': $($_.Exception.Message). Falling back to the script folder."
    Write-Warning $script:LogDirProblem
}
$LogStamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
# The .log is the one to open, written in the format CMTrace parses. The transcript beside it keeps the raw
# console record, which still holds the prompts, the plan and any error text that never reaches a log call.
$LogFile        = Join-Path -Path $LogDir -ChildPath "Windows-ISO-Updater_$LogStamp.log"
$TranscriptFile = Join-Path -Path $LogDir -ChildPath "Windows-ISO-Updater_${LogStamp}_console.txt"
Start-Transcript -Path $TranscriptFile | Out-Null

# Read by Write-CMTraceLog, which is defined further down but has to know where to write before any caller runs.
$script:CMTraceLog    = $LogFile
$script:LogComponent  = 'Startup'
$script:LogScriptName = if ($script:ScriptPath) { Split-Path -Leaf $script:ScriptPath } else { 'Windows-ISO-Updater.ps1' }

# Rotate logs: keep only the 30 most recent of each, delete the rest
foreach ($LogPattern in 'Windows-ISO-Updater_*.log', 'Windows-ISO-Updater_*_console.txt') {
    Get-ChildItem -Path $LogDir -Filter $LogPattern -File |
        Sort-Object -Property LastWriteTime -Descending |
        Select-Object -Skip 30 |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
# A run only has a DISM folder when a package failed, holding that package's DISM log.
Get-ChildItem -Path $LogDir -Filter 'Windows-ISO-Updater_*_DISM' -Directory -ErrorAction SilentlyContinue |
    Sort-Object -Property LastWriteTime -Descending |
    Select-Object -Skip 30 |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

$ProgressPreference = 'SilentlyContinue'
# What separates the sections of the console output: an empty line. Each step opens with its own ruled heading,
# so a rule here would only double it.
$LineBreak = ''

# Wall-clock start of the run plus the per-step durations collected by Invoke-Task, reported at the end.
$script:ScriptStartTime = Get-Date
$script:StepTimings = [System.Collections.Generic.List[psobject]]::new()
# Captured from the serviced image while it is still mounted, so the final report does not have to mount it again.
$script:FinalBuildString = $null
# Same idea as FinalBuildString, but the shipped display language, read from the offline SYSTEM hive.
$script:FinalImageLocale = $null
# The source media's installation language, the fallback whenever no image was mounted to read the hive.
$script:MediaLanguage = $null
# Set when an offline update cap held this build's cumulative update back, for the ISO's record and the build
# stamp. The build it was last logged for keeps the note to once per run.
$script:OfflineLcuCapRecord = $null
$script:OfflineLcuCapNoted  = $null
# Filled in as servicing happens, because by the time the tattoo is written the images are already
# dismounted and DISM's own log is the only other record of which package landed on which image.
$script:TattooServicing   = New-Object System.Collections.Generic.List[object]
# The packages that went into a recovery image only to bring its servicing stack forward, so the build record can
# judge each recovery image by its Safe OS result alone.
$script:WinReStackPackages = New-Object System.Collections.Generic.List[string]
$script:TattooResidueMB   = 0
$script:TattooResidueFound = New-Object System.Collections.Generic.List[string]
# Sampled as the run goes, because winre.wim only exists while its edition is mounted and install.wim is
# gone by the time the report runs, so neither can be measured after the fact.
$script:WimSizes = New-Object System.Collections.Generic.List[psobject]
# The recovery image serviced for the first edition, with the hash of the source it was made from, so the
# editions that ship the same one can take a copy instead of repeating the work.
$script:WinReCachePath = $null
$script:WinReCacheHash = $null
# The Defender exclusions this run added (-ExcludeWorkPathFromDefender), kept until the end of the run removes them.
$script:DefenderExclusionPaths = $null
# What recovery environment each edition carries, sampled while its install.wim index is mounted.
$script:WinReVersions = New-Object System.Collections.Generic.List[psobject]
# Keyed on WIM path and index, because reading a build costs a read-only mount and more than one caller wants it.
$script:WimBuildCache = @{}
# Each serviced edition's build, read while it is mounted, so the tattoo shows an edition whose LCU failed.
$script:EditionBuilds = New-Object System.Collections.Generic.List[object]
# Catalog titles by role, filled beside the KB tags because only the title names the product unambiguously.
$script:CatalogTitles = @{}
# The -DriverPath set, resolved once during validation and reused by every image the run services.
$script:DriverInfFiles = @()
$script:DriverHash     = $null
# Filled in while -ExtraFilesPath is copied, because by tattoo time the media already looks merged.
$script:ExtraFilesHash      = $null
$script:ExtraFilesCopied    = 0
$script:ExtraFileRecords    = @()
$script:ExtraFileOverwrites = New-Object System.Collections.Generic.List[string]
# Taken while a staged ISO is still local, so the stamp does not have to read it back over the wire.
$script:OutputIsoSha256 = $null
# Set only when -IsoPath was copied into $DlDir from a remote/cloud path, so the stamp can tell that copy
# apart from an ISO the user placed in $DlDir themselves - the two must never be cleaned up the same way.
$script:SourceLocalCopy = $null
# Read by Get-CatalogProductQuery for client media. Starts as -WindowsVersion, then corrected once the
# mounted (or stamped) image's own build number is known, so an ISO that does not match -WindowsVersion
# still gets the right catalog search.
$script:EffectiveWindowsVersion = $WindowsVersion
# Read the same way by every Server/client branch below. The image itself is the source of truth and
# overwrites this the moment one is extracted, so the deprecated -Server switch and the last build stamp
# only ever serve as a guess for the steps that have to run before any ISO is in hand.
$script:EffectiveServer = [bool]$Server
#endregion

#region Functions

#region Output and timing helpers
# The console shows only the time, because the run header gives the date and the .log records both on every line.
function Get-TimeStamp {
    param([datetime]$Date = (Get-Date))
    return $Date.ToString('[HH:mm:ss]', [System.Globalization.CultureInfo]::InvariantCulture)
}

# Where a top-level message's text starts: after the timestamp, a space, the symbol and another space. Lists,
# tables and boxes start here too, so everything on the console shares one left edge.
function Get-MessageColumn {
    return (Get-TimeStamp).Length + 3
}

# The indent a line is drawn with. Messages and rows go in steps of two spaces: the top level for headings and
# anything outside a step, then one level for a step's own lines, and deeper levels for detail under those.
# Inside a step, a line written at the top level is moved in a level, so every line of a step starts at least
# in the same column as its "Step finished" line. -InStep is for the tests; it defaults to whether a step is running.
function Get-ConsoleIndent {
    param(
        [int]$Lead,
        [bool]$InStep = [bool]$script:CurrentStep
    )
    if ($InStep -and $Lead -lt 2) { return 2 }
    return $Lead
}

function Get-FriendlyDate {
    param([datetime]$Date = (Get-Date))
    # Ordinal suffixes are English-only, so the month name is forced to invariant culture rather than
    # the thread culture the Locale line above already reports.
    $Day = $Date.Day
    $Suffix = if ($Day -in 11, 12, 13) { 'th' }
    else {
        switch ($Day % 10) {
            1 { 'st' }
            2 { 'nd' }
            3 { 'rd' }
            default { 'th' }
        }
    }
    return '{0} {1}{2} {3}' -f $Date.ToString('MMMM', [System.Globalization.CultureInfo]::InvariantCulture), $Day, $Suffix, $Date.Year
}

function Format-Duration {
    param([TimeSpan]$Duration)
    # Floored, because [int] rounds and would show 1h 36m as 2h 36m.
    if ($Duration.TotalHours -ge 1) { return ('{0}h {1:00}m {2:00}s' -f [math]::Floor($Duration.TotalHours), $Duration.Minutes, $Duration.Seconds) }
    if ($Duration.TotalMinutes -ge 1) { return ('{0}m {1:00}s' -f $Duration.Minutes, $Duration.Seconds) }
    return ('{0:N1}s' -f $Duration.TotalSeconds)
}

function Write-CMTraceLog {
    param(
        [string]$Message,
        [ValidateRange(1, 3)][int]$Type = 1,
        [string]$Component = $script:LogComponent,
        [int]$Line = 0
    )

    if (-not $script:CMTraceLog) { return }
    try {
        $Now = Get-Date
        # CMTrace reads the offset as minutes behind UTC, so a machine at UTC-5 writes +300.
        $Bias = [int](-[System.TimeZoneInfo]::Local.GetUtcOffset($Now).TotalMinutes)
        $Entry = '<![LOG[{0}]LOG]!><time="{1}{2}{3:000}" date="{4}" component="{5}" context="" type="{6}" thread="{7}" file="{8}:{9}">' -f
            # Indents and column padding only line things up on the console, so CMTrace gets single spaces.
            ("$Message".Trim() -replace '[ \t]{2,}', ' ').Replace(']LOG]!>', ']LOG] !>'),
            $Now.ToString('HH:mm:ss.fff'),
            $(if ($Bias -ge 0) { '+' } else { '-' }),
            [math]::Abs($Bias),
            $Now.ToString('MM-dd-yyyy'),
            "$Component".Replace('"', "'"),
            $Type,
            $PID,
            $script:LogScriptName,
            $Line
        [System.IO.File]::AppendAllText($script:CMTraceLog, $Entry + "`r`n", [System.Text.Encoding]::UTF8)
    }
    catch { }   # a log that cannot be written must never be the reason a build stops
}

# The width to wrap console output at, or 0 when it should not be wrapped. Output that is redirected has no
# edge to wrap at, and a host without a console buffer cannot report one.
function Get-ConsoleWidth {
    try {
        if ([Console]::IsOutputRedirected) { return 0 }
        return [int]$Host.UI.RawUI.BufferSize.Width
    }
    catch { return 0 }
}

# The characters the console output is drawn with, chosen once per run. Write-Host reaches the console through
# its Unicode API, so any character arrives intact, but the font of a classic console window may not carry it,
# and [Console]::Write (the progress line) goes through the console's code page, which turns anything outside it
# into '?'. So there are three sets:
# - Unicode: Windows Terminal, the VS Code terminal, or a UTF-8 console, whose fonts carry check marks and
#   rounded corners.
# - Oem: a classic console on code page 437, 850 or 858, which all have box drawing, blocks and a square root sign.
# - Ascii: every other code page, and always when output is redirected or the run is scheduled, so a file or a
#   transcript read somewhere else never holds a character it cannot show.
# The .log never gets any of them, and the transcript only ever holds what the console showed. The characters are
# written as [char] codes because the script itself stays ASCII, which Windows PowerShell 5.1 reads correctly
# whatever its encoding.
function Get-ConsoleStyleSet {
    param(
        [bool]$Redirected,
        [int]$CodePage,
        [bool]$WindowsTerminal,
        [bool]$VsCode,
        [bool]$Scheduled,
        [bool]$VirtualTerminal
    )
    $Kind =
        if ($Redirected -or $Scheduled) { 'Ascii' }
        elseif ($WindowsTerminal -or $VsCode -or $CodePage -eq 65001) { 'Unicode' }
        elseif ($CodePage -in 437, 850, 858) { 'Oem' }
        else { 'Ascii' }
    $Style = switch ($Kind) {
        'Unicode' {
            @{ Ok = [string][char]0x2713; Warn = '!'; Error = [string][char]0x2717; Rule = [string][char]0x2500; Side = [string][char]0x2502
                TopLeft = [string][char]0x256D; TopRight = [string][char]0x256E; BottomLeft = [string][char]0x2570; BottomRight = [string][char]0x256F }
        }
        'Oem' {
            @{ Ok = [string][char]0x221A; Warn = '!'; Error = 'x'; Rule = [string][char]0x2500; Side = [string][char]0x2502
                TopLeft = [string][char]0x250C; TopRight = [string][char]0x2510; BottomLeft = [string][char]0x2514; BottomRight = [string][char]0x2518 }
        }
        default {
            @{ Ok = '+'; Warn = '!'; Error = 'x'; Rule = '-'; Side = '|'; TopLeft = '+'; TopRight = '+'; BottomLeft = '+'; BottomRight = '+' }
        }
    }
    $Style.Kind = $Kind
    # The bar goes through the code page, so its blocks have to exist in the code page itself, even in Windows Terminal.
    $Blocks = $Kind -ne 'Ascii' -and $CodePage -in 437, 850, 858, 65001
    $Style.BarFill = if ($Blocks) { [string][char]0x2588 } else { '#' }
    $Style.BarEmpty = if ($Blocks) { [string][char]0x2591 } else { '-' }
    # Windows Terminal fills the tab and the taskbar button from an escape sequence. Anywhere else it would print.
    $Style.TaskbarProgress = (-not $Redirected) -and (-not $Scheduled) -and $WindowsTerminal -and $VirtualTerminal
    return $Style
}

function Get-ConsoleStyle {
    if (-not $script:ConsoleStyle) {
        $Redirected = $true
        $CodePage = 0
        try {
            $Redirected = [Console]::IsOutputRedirected
            $CodePage = [Console]::OutputEncoding.CodePage
        }
        catch { }
        $Vt = try { [bool]$Host.UI.SupportsVirtualTerminal } catch { $false }
        $script:ConsoleStyle = Get-ConsoleStyleSet -Redirected $Redirected -CodePage $CodePage -WindowsTerminal ([bool]$env:WT_SESSION) -VsCode ($env:TERM_PROGRAM -eq 'vscode') -Scheduled ([bool]$Scheduled) -VirtualTerminal $Vt
    }
    return $script:ConsoleStyle
}

# The window title names the step and its percentage, so a build can be followed from the taskbar.
function Set-ConsoleTitle {
    param(
        [string]$Step,
        [int]$Percent = -1
    )
    if (-not $script:BaseWindowTitle) { return }
    $Parts = @()
    if ($Percent -ge 0) { $Parts += "$Percent%" }
    if ($Step) { $Parts += $Step.TrimEnd('.') }
    $Parts += $script:BaseWindowTitle
    try { $Host.UI.RawUI.WindowTitle = $Parts -join ' - ' } catch { }
}

# Windows Terminal's tab and taskbar progress (OSC 9;4): a percentage, a busy state for -1, or nothing with -Clear.
# Written straight to the console, so the sequence never reaches the transcript, and ended with ST rather than
# BEL, which a terminal that does not know the sequence could ring.
function Set-TaskbarProgress {
    param(
        [int]$Percent = -1,
        [switch]$Clear
    )
    if (-not (Get-ConsoleStyle).TaskbarProgress) { return }
    $Esc = [char]27
    $Code =
        if ($Clear) { '0;0' }
        elseif ($Percent -lt 0) { '3;0' }
        else { "1;$([math]::Min(100, $Percent))" }
    try { [Console]::Write("$Esc]9;4;$Code$Esc\") } catch { }
}

# A step's heading: the description followed by a rule out to the console's edge, less the column a console wraps
# on (see Format-ProgressLine). $PrefixLength is what goes in front of it on the line, the timestamp and symbol.
function Format-StepHeader {
    param(
        [string]$Text,
        [int]$Width,
        [string]$Rule = '-',
        [int]$PrefixLength = 0
    )
    $Fill = if ($Width -gt 0) { $Width - 1 - $PrefixLength - $Text.Length - 1 } else { 3 }
    if ($Fill -lt 3) { return $Text }
    return "$Text " + ($Rule * $Fill)
}

# The finished run's summary in a box, as lines. A box wider than the console would wrap and fall apart, so then
# the rows are listed without one.
function Format-SummaryBox {
    param(
        [string]$Title,
        [System.Collections.Specialized.OrderedDictionary]$Rows,
        [int]$Width,
        [hashtable]$Style
    )
    $LabelWidth = (@($Rows.Keys) | ForEach-Object { "$_".Length } | Measure-Object -Maximum).Maximum
    $Body = @(foreach ($Key in $Rows.Keys) { "{0,-$LabelWidth}   {1}" -f $Key, $Rows[$Key] })
    $Inner = [math]::Max((($Body | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum), $Title.Length + 2)
    if ($Width -gt 0 -and $Inner + 4 -gt $Width - 1) {
        return @($Title) + @($Body | ForEach-Object { "  $_" })
    }
    $Lines = [System.Collections.Generic.List[string]]::new()
    $Lines.Add($Style.TopLeft + $Style.Rule + " $Title " + ($Style.Rule * ($Inner - $Title.Length - 1)) + $Style.TopRight)
    foreach ($Line in $Body) { $Lines.Add($Style.Side + ' ' + $Line.PadRight($Inner) + ' ' + $Style.Side) }
    $Lines.Add($Style.BottomLeft + ($Style.Rule * ($Inner + 2)) + $Style.BottomRight)
    return $Lines.ToArray()
}

# The box goes to the console, and the .log gets the same rows as plain lines.
function Write-SummaryBox {
    param(
        [string]$Title,
        [System.Collections.Specialized.OrderedDictionary]$Rows,
        [consolecolor]$ForegroundColor = 'Green'
    )
    # In the message column, like every other block of output.
    $Column = Get-MessageColumn
    $Width = Get-ConsoleWidth
    if ($Width -gt 0) { $Width -= $Column }
    foreach ($Line in (Format-SummaryBox -Title $Title -Rows $Rows -Width $Width -Style (Get-ConsoleStyle))) {
        Write-Host ((' ' * $Column) + $Line) -ForegroundColor $ForegroundColor
    }
    Write-CMTraceLog -Message $Title
    foreach ($Key in $Rows.Keys) { Write-CMTraceLog -Message "  ${Key}: $($Rows[$Key])" }
}

# Flashes the console window's taskbar button until the window is next in front. Compiled only when a run needs it.
function Invoke-ConsoleFlash {
    try {
        if (-not ('WisoConsoleFlash' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WisoConsoleFlash {
    [StructLayout(LayoutKind.Sequential)]
    private struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
    [DllImport("kernel32.dll")] private static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] private static extern bool FlashWindowEx(ref FLASHWINFO info);
    public static void Flash() {
        IntPtr Window = GetConsoleWindow();
        if (Window == IntPtr.Zero) { return; }
        FLASHWINFO Info = new FLASHWINFO();
        Info.cbSize = (uint)Marshal.SizeOf(typeof(FLASHWINFO));
        Info.hwnd = Window;
        Info.dwFlags = 2 | 12;   // FLASHW_TRAY | FLASHW_TIMERNOFG: the taskbar button, until the window is in front
        FlashWindowEx(ref Info);
    }
}
'@
        }
        [WisoConsoleFlash]::Flash()
    }
    catch { }   # a missing compiler or an unusual host is no reason for the end of a build to fail
}

# Run once as the run ends, however it ends: clears the taskbar progress, says in the title how it went, and for a
# run someone started by hand that took a minute or more, sounds the console bell and flashes the taskbar button,
# because they have probably switched to another window. A scheduled or unattended run has nobody to hear it.
function Complete-ConsoleRun {
    param([switch]$Failed)
    if ($script:ConsoleRunCompleted) { return }
    $script:ConsoleRunCompleted = $true
    Set-TaskbarProgress -Clear
    Set-ConsoleTitle -Step $(if ($Failed) { 'Stopped' } else { 'Finished' })
    if ($Unattended -or $Scheduled) { return }
    if (-not $script:ScriptStartTime -or ((Get-Date) - $script:ScriptStartTime).TotalSeconds -lt 60) { return }
    try {
        if ([Console]::IsOutputRedirected) { return }
        [Console]::Write([string][char]7)
    }
    catch { return }
    Invoke-ConsoleFlash
}

# Every exit goes through here, so the console is finished with before the transcript stops.
function Stop-RunLogging {
    Complete-ConsoleRun -Failed:([bool]$script:ConsoleSawError)
    Stop-Transcript
}

# The console cuts a long line at its edge, mid-word, and carries on at column 0. This breaks it between
# words instead, and starts each continuation $Indent columns in, so it lines up under the message rather
# than under the timestamp. A path has no spaces, so it breaks after a separator, and a word is only cut
# when it is wider than the console on its own.
function Format-WrappedText {
    param(
        [string]$Text,
        [int]$Width,
        [int]$Indent = 0
    )

    if ($Width -le 0 -or $Text.Length -le $Width) { return $Text }
    # On a narrow console a timestamp-wide indent would leave too little room for the message.
    if ($Indent -gt [math]::Floor($Width / 2)) { $Indent = 0 }
    $Pad = ' ' * $Indent
    $Lines = [System.Collections.Generic.List[string]]::new()
    $Rest = $Text
    while ($Rest.Length -gt $Width) {
        # The search starts past the indent, so a continuation cannot break inside its own padding.
        $Floor = $Indent + 1
        $Cut = $Rest.Substring(0, $Width + 1).LastIndexOf(' ')
        if ($Cut -ge $Floor) {
            $Head = $Rest.Substring(0, $Cut).TrimEnd()
            $Tail = $Rest.Substring($Cut + 1).TrimStart()
        }
        else {
            $Cut = $Rest.Substring(0, $Width).LastIndexOfAny([char[]]'\/_-')
            if ($Cut -lt $Floor) { $Cut = $Width - 1 }
            $Head = $Rest.Substring(0, $Cut + 1)
            $Tail = $Rest.Substring($Cut + 1)
        }
        $Lines.Add($Head)
        $Rest = $Pad + $Tail
    }
    $Lines.Add($Rest)
    return $Lines.ToArray()
}

# A progress line: one console line, such as "      [############--------]  47%  2m 13s", that is redrawn
# in place while a long operation runs and cleared when it ends. It is written straight to the console rather
# than through Write-Host, so it never reaches the transcript or the CMTrace log, and nothing is drawn when
# output is redirected. New-ProgressLine starts one, Update-ProgressLine redraws it, Clear-ProgressLine
# blanks it so the next message starts on a clean line, as it would have without it. A -Percent below 0 means
# the work has no percentage to show, and the line is the detail alone.
function Format-ProgressLine {
    param(
        [int]$Percent,
        [string]$Detail,
        [int]$Width,
        [int]$Indent = 0,
        [string]$Fill = '#',
        [string]$Empty = '-'
    )
    if ($Percent -lt 0) {
        if ($Indent + $Detail.Length -gt $Width - 1) { $Indent = 0 }
        $Line = (' ' * $Indent) + $Detail
        if ($Line.Length -gt $Width - 1) { $Line = $Line.Substring(0, [math]::Max(0, $Width - 1)) }
        return $Line
    }
    $Tail = ' {0,3}%  {1}' -f $Percent, $Detail
    # One column is kept free, because writing into the last column makes some consoles wrap, and a wrapped
    # line is one that \r cannot get back to.
    $BarWidth = [math]::Min(40, $Width - 1 - $Indent - $Tail.Length - 2)
    if ($BarWidth -lt 10) {
        $Indent = 0
        $BarWidth = [math]::Max(0, $Width - 1 - $Tail.Length - 2)
    }
    $Filled = [int][math]::Floor($BarWidth * $Percent / 100)
    $Line = (' ' * $Indent) + '[' + ($Fill * $Filled) + ($Empty * ($BarWidth - $Filled)) + ']' + $Tail
    # A detail too long for a narrow console is cut rather than allowed to wrap.
    if ($Line.Length -gt $Width - 1) { $Line = $Line.Substring(0, [math]::Max(0, $Width - 1)) }
    return $Line
}

# How far a transfer has got, such as "1.23 of 6.84 GB, 45 MB/s".
function Format-ByteProgress {
    param(
        [long]$Done,
        [long]$Total,
        [TimeSpan]$Elapsed
    )
    $Speed = if ($Elapsed.TotalSeconds -ge 1) { ', {0:N0} MB/s' -f ($Done / 1MB / $Elapsed.TotalSeconds) } else { '' }
    if ($Total -ge 1GB) { return ('{0:N2} of {1:N2} GB{2}' -f ($Done / 1GB), ($Total / 1GB), $Speed) }
    return ('{0:N0} of {1:N0} MB{2}' -f ($Done / 1MB), ($Total / 1MB), $Speed)
}

# Without an -Indent, the line goes one level under the text of the last timestamped message, which is the
# one it reports on, so no caller has to know how wide the timestamp is.
function New-ProgressLine {
    param([int]$Indent = -1)
    if ($Indent -lt 0) {
        $Indent = if ($script:LastTextColumn) { $script:LastTextColumn + 2 } else { (Get-MessageColumn) + 2 }
    }
    return @{ Width = (Get-ConsoleWidth); Indent = $Indent; Start = (Get-Date); Percent = -2; Detail = $null; Drawn = $false; Length = 0 }
}

# Redraws only when the percentage or the detail has changed. Without a -Detail, the time taken so far is shown.
function Update-ProgressLine {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [int]$Percent,
        [string]$Detail
    )
    if ($Percent -lt 0) { $Percent = -1 } else { $Percent = [math]::Min(100, $Percent) }
    if ($Percent -eq $State.Percent -and $Detail -eq $State.Detail) { return }
    $State.Percent = $Percent
    $State.Detail = $Detail
    if ($State.Width -le 0) { return }
    if (-not $Detail) { $Detail = Format-Duration ((Get-Date) - $State.Start) }
    try {
        $Style = Get-ConsoleStyle
        $Line = Format-ProgressLine -Percent $Percent -Detail $Detail -Width $State.Width -Indent $State.Indent -Fill $Style.BarFill -Empty $Style.BarEmpty
        # Padded out to the last line drawn, so a shorter redraw does not leave the end of the old one behind.
        [Console]::Write("`r" + $Line.PadRight([int]$State.Length))
        $State.Length = $Line.Length
        $State.Drawn = $true
    }
    catch { $State.Width = 0; return }   # a host without a real console, so stop trying
    # The title and the taskbar change only with the percentage, not with every redraw of the detail.
    if ($Percent -ne $State.Shown) {
        $State.Shown = $Percent
        Set-TaskbarProgress -Percent $Percent
        Set-ConsoleTitle -Step $script:CurrentStep -Percent $Percent
    }
}

function Clear-ProgressLine {
    param([Parameter(Mandatory)][hashtable]$State)
    if (-not $State.Drawn) { return }
    try { [Console]::Write("`r" + (' ' * ($State.Width - 1)) + "`r") } catch { }
    $State.Drawn = $false
    $State.Shown = $null
    Set-TaskbarProgress -Clear
    Set-ConsoleTitle -Step $script:CurrentStep
}

# The symbol in front of a message, from the line's color: green succeeded, yellow is a warning and red an error.
# Every other line gets a blank in its place, so messages at the same depth start in the same column.
function Get-ConsoleSymbol {
    param(
        [string]$Color,
        [hashtable]$Style
    )
    switch -Regex ($Color) {
        '^(Dark)?Green$'  { return $Style.Ok }
        '^(Dark)?Yellow$' { return $Style.Warn }
        '^(Dark)?Red$'    { return $Style.Error }
        default           { return ' ' }
    }
}

function Write-HostTimestamp {
    param (
        [string]$Message,
        [consolecolor]$ForegroundColor = $(try { ((Get-Host).ui.rawui.ForegroundColor) } catch { 'White' }),
        # Replaces the symbol the color would pick. A step heading uses it for its rule.
        [string]$Symbol,
        # What the .log gets, when it should not be the console text.
        [string]$LogMessage
    )

    $Style = Get-ConsoleStyle
    # The stamp has no date, so a run that goes past midnight says once that the day has changed.
    $Now = Get-Date
    if ($script:ConsoleDate -and $script:ConsoleDate -ne $Now.Date) {
        Write-Host "$(Get-TimeStamp -Date $Now)   The date is now $(Get-FriendlyDate -Date $Now)."
    }
    $script:ConsoleDate = $Now.Date
    if ("$ForegroundColor" -match '^(Dark)?Red$') { $script:ConsoleSawError = $true }

    # The console copy is wrapped to fit the window. The CMTrace log gets the message whole, on one line.
    if (-not $PSBoundParameters.ContainsKey('Symbol')) { $Symbol = Get-ConsoleSymbol -Color "$ForegroundColor" -Style $Style }
    # The symbol goes just before the text, after the message's own indent, so it stays beside what it marks.
    $Lead = $Message.Length - $Message.TrimStart().Length
    # A step's heading stays at the top level. Everything else follows the indent rules (see Get-ConsoleIndent).
    if (-not $PSBoundParameters.ContainsKey('Symbol')) { $Lead = Get-ConsoleIndent -Lead $Lead }
    $Line = "$(Get-TimeStamp -Date $Now) " + (' ' * $Lead) + "$Symbol " + $Message.TrimStart()
    $Indent = (Get-MessageColumn) + $Lead
    # Where this message's text starts, so a progress line that follows can sit one level under it.
    $script:LastTextColumn = $Indent
    foreach ($Part in (Format-WrappedText -Text $Line -Width (Get-ConsoleWidth) -Indent $Indent)) {
        Write-Host $Part -ForegroundColor $ForegroundColor
    }
    if (-not $PSBoundParameters.ContainsKey('LogMessage')) { $LogMessage = $Message }
    Write-CMTraceLog -Message $LogMessage -Type (Get-LogSeverity -Color "$ForegroundColor") -Line $MyInvocation.ScriptLineNumber
}

# Red and Yellow already mean fatal and warning throughout this script, so CMTrace's severity comes free.
function Get-LogSeverity {
    param([string]$Color)
    switch -Regex ($Color) {
        '^(Dark)?Red$'    { return 3 }
        '^(Dark)?Yellow$' { return 2 }
        default           { return 1 }
    }
}

# For tables and lists, where a timestamp on every row would break the columns but the .log still needs the rows.
function Write-HostLog {
    param (
        [string]$Message,
        [consolecolor]$ForegroundColor = $(try { ((Get-Host).ui.rawui.ForegroundColor) } catch { 'White' })
    )

    if (-not "$Message".Trim()) { Write-Host ''; return }
    # Rows start in the message column, so a list or table lines up with the timestamped lines around it, and
    # inside a step they move in a level like the step's own lines (see Get-ConsoleIndent).
    $Lead = Get-ConsoleIndent -Lead ($Message.Length - $Message.TrimStart().Length)
    $Line = (' ' * ((Get-MessageColumn) + $Lead)) + $Message.TrimStart()
    foreach ($Part in (Format-WrappedText -Text $Line -Width (Get-ConsoleWidth) -Indent ((Get-MessageColumn) + $Lead))) {
        Write-Host $Part -ForegroundColor $ForegroundColor
    }
    if ("$Message".Trim()) {
        Write-CMTraceLog -Message $Message -Type (Get-LogSeverity -Color "$ForegroundColor") -Line $MyInvocation.ScriptLineNumber
    }
}

function Invoke-Task {
    param(
        [string]$Description,
        [scriptblock]$ScriptBlock
    )

    # Naming the component after the step is what makes CMTrace's filter useful on a log this long.
    $PreviousComponent = $script:LogComponent
    $PreviousStep = $script:CurrentStep
    $script:LogComponent = $Description
    $script:CurrentStep = $Description
    # A heading in cyan with a rule out to the edge, so each step stands out from the long stretches of DISM output.
    $Style = Get-ConsoleStyle
    $Heading = Format-StepHeader -Text $Description -Width (Get-ConsoleWidth) -Rule $Style.Rule -PrefixLength ((Get-TimeStamp).Length + 3)
    Write-HostTimestamp $Heading -ForegroundColor Cyan -Symbol $Style.Rule -LogMessage $Description
    Set-ConsoleTitle -Step $Description
    $StepStart = Get-Date
    try {
        & $ScriptBlock
    }
    catch {
        # PowerShell prints an uncaught error to the console only, so without this the .log just stops.
        Write-CMTraceLog -Message "$Description failed: $($_.Exception.Message)" -Type 3 -Line $_.InvocationInfo.ScriptLineNumber
        throw
    }
    finally {
        # Recorded in a finally block so a step that throws still contributes to the timing summary.
        $Elapsed = (Get-Date) - $StepStart
        $script:StepTimings.Add([pscustomobject]@{ Description = $Description; Duration = $Elapsed })
        Write-HostTimestamp "  Step finished in $(Format-Duration $Elapsed)."
        $script:LogComponent = $PreviousComponent
        $script:CurrentStep = $PreviousStep
        Set-ConsoleTitle -Step $PreviousStep
    }
    Write-Host $LineBreak
}
#endregion

#region Disk space and path checks
# Returns the free space (GB, rounded to two decimals) on the drive that holds the given path, or $null.
function Get-DriveFreeGB {
    param([string]$Path)
    try {
        $Qualifier = (Split-Path -Path $Path -Qualifier -ErrorAction SilentlyContinue)
        # A UNC path has no qualifier, and guessing the system drive would report a number for the wrong
        # volume, so say nothing rather than something false.
        if (-not $Qualifier) { return $null }
        $Drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$Qualifier'" -ErrorAction Stop
        if ($Drive -and $Drive.FreeSpace) {
            return [math]::Round($Drive.FreeSpace / 1GB, 2)
        }
    }
    catch { }
    return $null
}

# True when a path is not on a local disk: a UNC share, a mapped network drive, or a drive letter that does
# not exist in this session. Mappings are per-logon-session, so a mapped drive that works interactively is
# simply absent when the scheduled task runs.
function Test-RemotePath {
    param([Parameter(Mandatory)][string]$Path)
    if ("$Path" -match '^\\\\') { return $true }
    $Qualifier = try { Split-Path -Path $Path -Qualifier -ErrorAction SilentlyContinue } catch { $null }
    if (-not $Qualifier) { return $false }
    try {
        $Drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$Qualifier'" -ErrorAction Stop
        if (-not $Drive) { return $true }
        return ([int]$Drive.DriveType -eq 4)
    }
    catch { return $false }   # WMI is not answering, so assume local and carry on as before
}

# Proves the finished ISO can actually be written before the build starts, by creating the destination
# folder and writing a probe file into it. Returns a sentence describing the problem, or $null when the
# location is usable. oscdimg runs at the very end of a build measured in hours, so an unwritable output
# folder that is only discovered there throws away all of that work.
function Get-OutputPathProblem {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [string]$FilePath
    )
    if ($FilePath) {
        # Character checks come first: Test-Path itself throws on a path containing something like a pipe.
        $BadPathChar = @($FilePath.ToCharArray() | Where-Object { [System.IO.Path]::GetInvalidPathChars() -contains $_ })
        if ($BadPathChar.Count -gt 0) {
            return "'$FilePath' contains a character Windows does not allow in a path."
        }
        $Leaf = Split-Path -Path $FilePath -Leaf
        if (-not $Leaf) { return "'$FilePath' does not name a file. Pass -OutputIsoPath a full file name, such as D:\ISOs\Windows11.iso." }
        $BadNameChar = @($Leaf.ToCharArray() | Where-Object { [System.IO.Path]::GetInvalidFileNameChars() -contains $_ })
        if ($BadNameChar.Count -gt 0) {
            return "The file name '$Leaf' contains a character Windows does not allow in a file name."
        }
    }
    if (-not $Directory) { return "'$FilePath' has no folder part, so there is nowhere to write the ISO." }
    # -ErrorAction Stop inside a try is the only reliable way to quieten Test-Path here: an unreachable share
    # raises an IOException that SilentlyContinue does not suppress.
    $DirectoryExists = try { Test-Path -LiteralPath $Directory -ErrorAction Stop } catch { $false }
    if (-not $DirectoryExists) {
        try { New-Item -ItemType Directory -Path $Directory -Force -ErrorAction Stop | Out-Null }
        catch { return "The output folder '$Directory' does not exist and could not be created: $($_.Exception.Message)" }
    }
    # An ISO left at the target path by a previous run is deleted before oscdimg writes, so a copy that is
    # mounted in Explorer or being read by something else blocks the build just as surely as a bad folder.
    $TargetExists = if ($FilePath) { try { Test-Path -LiteralPath $FilePath -PathType Leaf -ErrorAction Stop } catch { $false } } else { $false }
    if ($TargetExists) {
        try {
            $Handle = [System.IO.File]::Open($FilePath, 'Open', 'Read', 'None')
            $Handle.Close()
        }
        catch {
            return "An ISO already exists at '$FilePath' and something else has it open, so it cannot be replaced. Dismount it or close whatever is using it: $($_.Exception.Message)"
        }
    }
    $Probe = Join-Path -Path $Directory -ChildPath ('wiso-write-test-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($Probe, 'Windows-ISO-Updater write test')
    }
    catch {
        return "The output folder '$Directory' cannot be written to: $($_.Exception.Message)"
    }
    finally {
        Remove-Item -LiteralPath $Probe -Force -ErrorAction SilentlyContinue
    }
    return $null
}

# An export stages a second copy of the image beside the original, so both must fit at the same time.
# Returns $false (and explains why) when the working drive no longer has room, so the caller can skip
# the shrink instead of failing a build that is otherwise finished.
function Test-RoomForExport {
    param(
        [Parameter(Mandatory)][string]$SourceImage,
        [string]$Label = 'image'
    )
    $Free = Get-DriveFreeGB -Path $WorkRoot
    if ($null -eq $Free) { return $true }
    $SourceGB = try { (Get-Item -LiteralPath $SourceImage -ErrorAction Stop).Length / 1GB } catch { return $true }
    $NeedGB = [math]::Round($SourceGB * 1.1, 2)
    if ($Free -lt $NeedGB) {
        Write-HostTimestamp "  Skipping the $Label re-export: staging a copy needs about $NeedGB GB, but only $Free GB is free on the working drive." -ForegroundColor Yellow
        return $false
    }
    return $true
}

# Detects the currently-installed Windows version/architecture so the Fido download request can reuse it.
function Get-InstalledWindowsInfo {
    $Arch = switch ($env:PROCESSOR_ARCHITECTURE) {
        'AMD64' { 'x64' }
        'ARM64' { 'arm64' }
        'x86'   { 'x86' }
        default { 'x64' }
    }
    [PSCustomObject]@{ Architecture = $Arch }
}
#endregion

#region Downloads
# The percentage on one of robocopy's progress lines, such as "  12.5%", or $null for any other line.
function Get-RobocopyPercent {
    param([string]$Line)
    if ($Line -notmatch '^\s*(\d{1,3})(?:[.,]\d+)?%\s*$') { return $null }
    return [math]::Min(100, [int]$Matches[1])
}

# Moves one multi-GB file with robocopy, which retries a share that blips and whose /J unbuffered mode is
# measurably faster than Copy-Item over SMB. /COPY:DAT is the important part: it takes data, attributes and
# timestamps only, deliberately leaving out S (the ACL), O (the owner) and U (auditing), so a file landing
# on a share inherits that share's permissions and one coming off a share does not carry the server's ACL
# onto the local disk. Throws unless the destination ends up byte-for-byte the size of the source.
# The destination must keep the source file name, which is all this script ever asks of it.
function Copy-LargeFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination
    )
    $SourceLength = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length
    $Started = Get-Date

    if (Get-Command -Name 'robocopy.exe' -ErrorAction SilentlyContinue) {
        $SourceDir = Split-Path -Path $Path -Parent
        $TargetDir = Split-Path -Path $Destination -Parent
        # A trailing backslash escapes the closing quote PowerShell adds around an argument containing a
        # space, which is how robocopy ends up seeing two paths run together as one.
        foreach ($Name in 'SourceDir', 'TargetDir') {
            $Value = (Get-Variable -Name $Name -ValueOnly).TrimEnd('\')
            if ($Value -match '^[A-Za-z]:$') { $Value += '\' }
            Set-Variable -Name $Name -Value $Value
        }
        # No /NP or /NFL, because robocopy only reports its percentage with both left off. The percentage lines
        # drive the progress line and are dropped, so the output kept for an error message stays short.
        $RoboArgs = @($SourceDir, $TargetDir, (Split-Path -Leaf $Path),
            '/COPY:DAT', '/J', '/R:2', '/W:5', '/NJH', '/NJS', '/NDL')
        $Progress = New-ProgressLine
        try {
            $RoboOutput = & robocopy.exe @RoboArgs 2>&1 | ForEach-Object {
                $Line = "$_"
                $Percent = Get-RobocopyPercent -Line $Line
                if ($null -eq $Percent) { $Line }
                elseif ($Percent -ne $Progress.Percent) {
                    $Detail = Format-ByteProgress -Done ([long]($SourceLength * $Percent / 100)) -Total $SourceLength -Elapsed ((Get-Date) - $Started)
                    Update-ProgressLine -State $Progress -Percent $Percent -Detail $Detail
                }
            }
        }
        finally { Clear-ProgressLine -State $Progress }
        # robocopy counts anything under 8 as success (0 is "already identical", 1 is "copied").
        if ($LASTEXITCODE -ge 8) {
            $Detail = (@($RoboOutput) | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' '
            throw "robocopy returned exit code $LASTEXITCODE. $Detail"
        }
    }
    else {
        # Only reachable where robocopy has been removed or blocked, and losing a finished build over that
        # would be worse than a slower copy.
        Copy-Item -LiteralPath $Path -Destination $Destination -Force -ErrorAction Stop
    }

    $Copied = Get-Item -LiteralPath $Destination -ErrorAction SilentlyContinue
    if (-not $Copied) { throw "nothing arrived at '$Destination'" }
    if ($Copied.Length -ne $SourceLength) {
        throw "the copy at '$Destination' is $($Copied.Length) bytes against $SourceLength bytes at the source, so it did not arrive intact"
    }
    $Elapsed = (Get-Date) - $Started
    $SpeedMB = if ($Elapsed.TotalSeconds -gt 0) { ($SourceLength / 1MB) / $Elapsed.TotalSeconds } else { 0 }
    Write-HostTimestamp ('  Copied {0:N2} GB in {1} ({2:N0} MB/s).' -f ($SourceLength / 1GB), (Format-Duration $Elapsed), $SpeedMB)
}

# Whether BITS can transfer anything for this logon session. BITS only moves a job while its owner is logged
# on interactively (the INTERACTIVE group, which RDP and runas sessions also carry), unless the owner is a
# service account (SYSTEM, LOCAL SERVICE, NETWORK SERVICE), whose jobs always run. A scheduled task that runs
# as a named user "whether the user is logged on or not" gets a batch logon instead, and its job just waits.
function Test-BitsUsable {
    param(
        [string]$UserSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value,
        [string[]]$GroupSids = @([System.Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value })
    )
    if ($UserSid -in 'S-1-5-18', 'S-1-5-19', 'S-1-5-20') { return $true }
    return ($GroupSids -contains 'S-1-5-4')
}

# Downloads a file with BITS when available (resumable, shows progress) and falls back to
# Invoke-WebRequest. Returns $true on success. Never throws.
function Get-FileDownload {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination
    )

    # The final name only appears once the file is complete, because later runs reuse whatever exists under it.
    $Partial = "$Destination.partial"
    Remove-Item -LiteralPath $Partial -Force -ErrorAction SilentlyContinue

    # Prefer BITS: it is resumable and far more reliable for multi-GB downloads. Where this logon session
    # cannot use it, go straight to Invoke-WebRequest below rather than wait on a job that will never start.
    $UseBits = [bool](Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue)
    if ($UseBits -and -not (Test-BitsUsable)) {
        $UseBits = $false
        Write-HostTimestamp '  BITS only runs for a signed-in user, and this run is a scheduled task for a user who is not signed in, so the file is downloaded directly.'
    }
    if ($UseBits) {
        $Job = $null
        $Progress = $null
        try {
            Write-HostTimestamp '  Downloading with BITS...'
            # Started in the background and polled, so the bytes transferred can be shown as it goes.
            $Job = Start-BitsTransfer -Source $Url -Destination $Partial -Description 'Windows download' -Asynchronous -ErrorAction Stop
            $Progress = New-ProgressLine
            $LastBytes = [long]-1
            $Idle = [System.Diagnostics.Stopwatch]::StartNew()
            while ($Job.JobState -in 'Queued', 'Connecting', 'Transferring', 'TransientError') {
                $Done = [long]$Job.BytesTransferred
                $Total = $Job.BytesTotal
                # The total reads as the largest 64-bit number until the server has said how big the file is.
                if ($Total -gt 0 -and $Total -lt [uint64]::MaxValue) {
                    $Detail = Format-ByteProgress -Done $Done -Total ([long]$Total) -Elapsed ((Get-Date) - $Progress.Start)
                    Update-ProgressLine -State $Progress -Percent ([int][math]::Floor(100 * $Done / $Total)) -Detail $Detail
                }
                # BITS keeps retrying a dead connection for days, so give up on one that has gone quiet and
                # let the direct download below have a go. A job that has not received its first byte gets
                # less time, because one BITS will never run (see Test-BitsUsable) looks just like that.
                $IdleLimit = if ($Done -gt 0) { 5 } else { 2 }
                if ($Done -ne $LastBytes) { $LastBytes = $Done; $Idle.Restart() }
                elseif ($Idle.Elapsed.TotalMinutes -ge $IdleLimit) { throw "no data arrived for $IdleLimit minutes (BITS state: $($Job.JobState))" }
                Start-Sleep -Milliseconds 500
            }
            Clear-ProgressLine -State $Progress
            if ($Job.JobState -ne 'Transferred') { throw "the job stopped in state $($Job.JobState): $("$($Job.ErrorDescription)".Trim())" }
            Complete-BitsTransfer -BitsJob $Job -ErrorAction Stop
            $Job = $null
            Move-Item -LiteralPath $Partial -Destination $Destination -Force -ErrorAction Stop
            return $true
        }
        catch {
            if ($Progress) { Clear-ProgressLine -State $Progress }
            if ($Job) { Remove-BitsTransfer -BitsJob $Job -ErrorAction SilentlyContinue; $Job = $null }
            Write-HostTimestamp "  BITS transfer failed ($($_.Exception.Message)). Falling back to a direct download..." -ForegroundColor Yellow
            Remove-Item -LiteralPath $Partial -Force -ErrorAction SilentlyContinue
        }
        finally {
            # Reached with a job still set only when the run is stopped mid-download (Ctrl+C), which would
            # otherwise leave BITS fetching a file nobody will collect.
            if ($Progress) { Clear-ProgressLine -State $Progress }
            if ($Job) { Remove-BitsTransfer -BitsJob $Job -ErrorAction SilentlyContinue }
        }
    }

    # Fallback: Invoke-WebRequest. Slower and not resumable, but dependency-free.
    try {
        Write-HostTimestamp '  Downloading with Invoke-WebRequest...'
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Url -OutFile $Partial -UseBasicParsing -ErrorAction Stop
        Move-Item -LiteralPath $Partial -Destination $Destination -Force -ErrorAction Stop
        return $true
    }
    catch {
        Write-HostTimestamp "  Download failed: $($_.Exception.Message)" -ForegroundColor Red
        Remove-Item -LiteralPath $Partial -Force -ErrorAction SilentlyContinue
    }
    return $false
}

# Catalog packages carry their own SHA-1 in the file name (name_<40 hex>.msu), which proves the file is whole.
# A name without one falls back to the signature. An unsigned result passes there, since not every older
# package is embedded-signed and DISM still checks the package when it is added.
function Test-UpdatePackageFile {
    param([Parameter(Mandatory)][string]$Path)

    if ((Split-Path -Leaf $Path) -match '_([0-9a-fA-F]{40})\.(msu|cab)$') {
        $Expected = $Matches[1]
        return ((Get-FileHash -LiteralPath $Path -Algorithm SHA1).Hash -eq $Expected)
    }
    $Signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($Signature.Status -eq 'Valid') { return ($Signature.SignerCertificate.Subject -match 'O=Microsoft Corporation') }
    return ($Signature.Status -ne 'HashMismatch')
}

# Verifies a download URL points at an official Microsoft-owned host over HTTPS, so the script never
# downloads content from somewhere it should not. Microsoft serves ISOs and updates from hosts under
# microsoft.com, windowsupdate.com, and delivery.mp.microsoft.com. Returns $true only for an https:// URL
# whose host is one of those domains or a subdomain of them. Using the parsed Host (not a substring of
# the raw URL) avoids spoofing like "microsoft.com.evil.example".
function Test-MicrosoftDownloadUrl {
    param([string]$Url)
    if (-not $Url) { return $false }
    try { $Uri = [Uri]$Url } catch { return $false }
    if ($Uri.Scheme -ne 'https') { return $false }
    return ($Uri.Host -match '(?i)(^|\.)(microsoft\.com|windowsupdate\.com)$')
}

# Verifies the Fido helper is being fetched from the official pbatard/Fido repository on GitHub over
# HTTPS. Fido is downloaded and then executed, so a URL pointing anywhere else is arbitrary code
# execution. The parsed Host and path are checked (not a substring of the raw URL) so lookalikes such as
# "github.com.evil.example" or "/evil/pbatard/Fido/" are rejected.
function Test-FidoUrl {
    param([string]$Url)
    if (-not $Url) { return $false }
    try { $Uri = [Uri]$Url } catch { return $false }
    if ($Uri.Scheme -ne 'https') { return $false }
    if ($Uri.Host -notin @('github.com', 'raw.githubusercontent.com', 'objects.githubusercontent.com', 'codeload.github.com')) { return $false }
    return ($Uri.AbsolutePath -match '(?i)^/pbatard/Fido/')
}

# Validates a downloaded Fido.ps1 BEFORE it is executed. Fido is not code-signed, so there is no
# signature to check, so instead this confirms the file really is Fido and contains nothing that Fido has
# any business doing. Checks, in order: the pinned SHA-256 (-FidoSha256), a sane file size, that
# it parses as PowerShell, that it carries Fido's header and -GetUrl parameter, and that it invokes no
# code-execution, persistence or security-tampering commands. Parsing only builds an AST - it never runs
# the script. Returns $true if the file passes.
function Test-FidoScript {
    param([Parameter(Mandatory)][string]$Path)

    $Hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction SilentlyContinue).Hash
    Write-HostTimestamp "  Fido SHA-256: $Hash"
    if ($FidoSha256) {
        if ($Hash -ne $FidoSha256.Trim()) {
            Write-HostTimestamp "  Fido does not match the pinned SHA-256 ($($FidoSha256.Trim())). Refusing to run it." -ForegroundColor Red
            return $false
        }
        Write-HostTimestamp '  Fido matches the pinned SHA-256.' -ForegroundColor Green
    }

    # A 404/HTML error page or a truncated download is nothing like the real ~55 KB script.
    $Size = (Get-Item -LiteralPath $Path).Length
    if ($Size -lt 20KB -or $Size -gt 1MB) {
        Write-HostTimestamp "  The downloaded Fido helper is $Size bytes, which is not a plausible size for Fido.ps1. Refusing to run it." -ForegroundColor Red
        return $false
    }

    $ParseErrors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) {
        Write-HostTimestamp "  The downloaded Fido helper is not valid PowerShell ($($ParseErrors.Count) parse error(s)). Refusing to run it." -ForegroundColor Red
        return $false
    }

    $Text = Get-Content -LiteralPath $Path -Raw
    if ($Text -notmatch '(?im)^#\s*Fido\s+v[\d.]+' -or $Text -notmatch '(?i)Copyright[^\r\n]*Pete Batard') {
        Write-HostTimestamp '  The downloaded file does not look like Fido (its header and copyright notice are missing). Refusing to run it.' -ForegroundColor Red
        return $false
    }

    $ParamNames = @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    if ('GetUrl' -notin $ParamNames) {
        Write-HostTimestamp '  The downloaded Fido helper does not declare the -GetUrl parameter this script relies on. Refusing to run it.' -ForegroundColor Red
        return $false
    }

    # Fido resolves and downloads ISOs, so it never needs to run generated code, spawn shells, install
    # services or scheduled tasks, or touch the registry, boot configuration or Defender.
    $Banned = @(
        'Invoke-Expression', 'iex', 'Set-ExecutionPolicy', 'Register-ScheduledTask', 'schtasks', 'schtasks.exe',
        'New-Service', 'Set-Service', 'sc.exe', 'Add-MpPreference', 'Set-MpPreference', 'New-LocalUser',
        'Add-LocalGroupMember', 'reg', 'reg.exe', 'regedit', 'regedit.exe', 'regsvr32', 'regsvr32.exe',
        'bcdedit', 'bcdedit.exe', 'certutil', 'certutil.exe', 'bitsadmin', 'bitsadmin.exe', 'mshta', 'mshta.exe',
        'rundll32', 'rundll32.exe', 'wmic', 'wmic.exe', 'vssadmin', 'vssadmin.exe', 'diskpart', 'diskpart.exe',
        'cmd', 'cmd.exe', 'powershell', 'powershell.exe', 'pwsh', 'pwsh.exe',
        'msiexec', 'msiexec.exe', 'wscript', 'wscript.exe', 'cscript', 'cscript.exe',
        'msbuild', 'msbuild.exe', 'installutil', 'installutil.exe', 'regasm', 'regasm.exe',
        'regsvcs', 'regsvcs.exe'
    )
    $Used = $Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.CommandAst] }, $true) |
        ForEach-Object { $_.GetCommandName() } | Where-Object { $_ }
    $Hits = @($Used | Where-Object { $Banned -contains $_ } | Sort-Object -Unique)
    if ($Hits.Count -gt 0) {
        Write-HostTimestamp "  The downloaded Fido helper calls commands Fido has no reason to use: $($Hits -join ', '). Refusing to run it." -ForegroundColor Red
        return $false
    }

    # Catch the same thing hidden behind obfuscation rather than a plain command call.
    if ($Text -match '(?i)FromBase64String|-\s*Encoded\s*Command|\benc\b\s+[A-Za-z0-9+/=]{40,}') {
        Write-HostTimestamp '  The downloaded Fido helper contains encoded/obfuscated code. Refusing to run it.' -ForegroundColor Red
        return $false
    }

    return $true
}
#endregion

#region Getting the ISO
# Uses the community "Fido" helper (which queries Microsoft's own software-download servers) to resolve
# the official, matching Windows ISO download URL. The helper is fetched only from the official GitHub
# repository, validated before it runs (see Test-FidoScript), then run out-of-process with -GetUrl so it
# cannot touch this script's session. Returns the resulting URL string, or $null on failure. The
# resolved URL is verified to point at an official Microsoft host before being returned.
# Fido: https://github.com/pbatard/Fido
function Get-WindowsIsoUrl {
    param(
        [Parameter(Mandatory)][string]$Version,       # 10 or 11
        [Parameter(Mandatory)][string]$Release,        # e.g. Latest, 25H2
        [Parameter(Mandatory)][string]$Language,       # e.g. English
        [Parameter(Mandatory)][string]$Architecture    # x64 / arm64 / x86
    )

    if (-not (Test-FidoUrl -Url $FidoUrl)) {
        Write-HostTimestamp "  The Fido URL does not point at the official https://github.com/pbatard/Fido repository. Refusing to download and run it: $FidoUrl" -ForegroundColor Red
        Write-HostTimestamp '  Download an ISO yourself and re-run with -IsoPath "C:\path\to\Windows.iso".' -ForegroundColor Yellow
        return $null
    }

    $FidoScript = Join-Path -Path $env:TEMP -ChildPath "Fido_$(Get-Date -Format 'yyyyMMdd_HHmmss').ps1"
    Write-HostTimestamp '  Fetching the Fido download helper from GitHub...'
    if (-not (Get-FileDownload -Url $FidoUrl -Destination $FidoScript)) {
        Write-HostTimestamp '  Could not download the Fido helper. Provide an ISO manually with -IsoPath instead.' -ForegroundColor Red
        return $null
    }

    if (-not (Test-FidoScript -Path $FidoScript)) {
        Remove-Item -LiteralPath $FidoScript -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp '  Download an ISO yourself and re-run with -IsoPath "C:\path\to\Windows.iso".' -ForegroundColor Yellow
        return $null
    }
    Write-HostTimestamp '  Verified the Fido helper came from the official repository and passed its content checks.' -ForegroundColor Green

    Write-HostTimestamp "  Asking Microsoft (via Fido) for the Windows $Version ($Release, $Language, $Architecture) ISO link..."
    $Url = $null
    $Output = $null
    $FidoExit = $null
    $Attempts = $FidoRetryCount + 1
    try {
        for ($Attempt = 1; $Attempt -le $Attempts; $Attempt++) {
            if ($Attempt -gt 1) {
                # Microsoft's anti-bot check ("Sentinel") rejects bursts of requests but usually lets a
                # later one through, and Fido starts a fresh session each time, so backing off is worth it.
                $Wait = [Math]::Min(120, 20 * [Math]::Pow(3, $Attempt - 2))
                Write-HostTimestamp "  Attempt $($Attempt - 1) of $Attempts failed. Waiting $Wait seconds before retrying..." -ForegroundColor Yellow
                Start-Sleep -Seconds $Wait
                Write-HostTimestamp "  Retrying (attempt $Attempt of $Attempts)..."
            }

            $Output = $null
            $FidoExit = $null
            try {
                # -GetUrl makes Fido print only the resolved download URL and exit, without downloading anything.
                $FidoArgs = @{
                    Win    = $Version
                    Rel    = $Release
                    Lang   = $Language
                    Arch   = $Architecture
                    GetUrl = $true
                }
                if ($VerbosePreference -ne 'SilentlyContinue') { $FidoArgs['Verbose'] = $true }

                # Prefer running Fido in its own Windows PowerShell process: it keeps third-party code out of
                # this session, and Fido targets Windows PowerShell.
                $WinPs = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
                if (Test-Path -LiteralPath $WinPs) {
                    $ChildArgs = @(
                        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $FidoScript,
                        '-Win', $Version, '-Rel', $Release, '-Lang', $Language, '-Arch', $Architecture, '-GetUrl'
                    )
                    if ($VerbosePreference -ne 'SilentlyContinue') { $ChildArgs += '-Verbose' }
                    $Output = & $WinPs @ChildArgs 2>&1
                    $FidoExit = $LASTEXITCODE
                }
                else {
                    $Output = & $FidoScript @FidoArgs 2>&1
                }
                $Url = ($Output | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)
                if ($Url) { $Url = $Url.ToString().Trim(); break }
            }
            catch {
                Write-HostTimestamp "  Fido could not resolve a download URL: $($_.Exception.Message)" -ForegroundColor Red
            }

            $Reason = @($Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '(?i)^error' }) | Select-Object -Last 1
            if ($Reason) { Write-HostTimestamp "  Fido: $Reason" -ForegroundColor Yellow }
        }
    }
    finally {
        Remove-Item -LiteralPath $FidoScript -Force -ErrorAction SilentlyContinue
    }

    if (-not $Url) {
        Write-HostTimestamp "  Fido did not return a download URL after $Attempts attempt(s). Microsoft may have changed its download page, throttled this IP address, or the requested release/language is unavailable." -ForegroundColor Red

        # Fido explains the real reason on its own output (rate limiting, unknown release, HTTP errors), so
        # show it rather than leaving the user with only the generic message above.
        $Lines = @($Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        if ($Lines.Count -gt 0) {
            Write-HostTimestamp "  Fido reported$(if ($null -ne $FidoExit) { " (exit code $FidoExit)" }):" -ForegroundColor Yellow
            $Lines | Select-Object -Last 25 | ForEach-Object { Write-HostTimestamp "    $_" -ForegroundColor Gray }
        }
        else {
            Write-HostTimestamp "  Fido produced no output$(if ($null -ne $FidoExit) { " (exit code $FidoExit)" })." -ForegroundColor Yellow
        }

        Write-HostTimestamp '  Re-run this script with -Verbose to get Fido''s full diagnostics.' -ForegroundColor Yellow
        Write-HostTimestamp '  "Sentinel marked this request as rejected" or a "715-123130" error means Microsoft''s anti-bot check refused the request - usually because this IP address has asked for ISO links too often. Wait a while, try a different network, or just download the ISO yourself.' -ForegroundColor Yellow
        Write-HostTimestamp '  Microsoft''s Media Creation Tool uses different servers and usually still works - re-run with -UseMct to have this script open it for you.' -ForegroundColor Yellow
        Write-HostTimestamp '  Download an ISO yourself and re-run with -IsoPath "C:\path\to\Windows.iso".' -ForegroundColor Yellow
        return $null
    }

    if (-not (Test-MicrosoftDownloadUrl -Url $Url)) {
        $BadHost = try { ([Uri]$Url).Host } catch { '(unparseable)' }
        Write-HostTimestamp "  The resolved download URL does not point at an official Microsoft host (host: $BadHost). Refusing to download it." -ForegroundColor Red
        return $null
    }
    Write-HostTimestamp "  Verified the ISO download comes from an official Microsoft host: $(([Uri]$Url).Host)" -ForegroundColor Green
    return $Url
}

# Translates the Fido-style language name (-Language) into the locale code the Media Creation Tool wants
# for /MediaLangCode. Falls back to en-US when the name cannot be matched.
function Get-MctLanguageCode {
    param([Parameter(Mandatory)][string]$Name)

    if ($MctLangCode) { return $MctLangCode }

    # Names where Microsoft's ISO list and .NET's culture names disagree, or where the generic lookup
    # below would pick the wrong region.
    switch -Regex ($Name) {
        '(?i)^english international$'          { return 'en-GB' }
        '(?i)^english$'                        { return 'en-US' }
        '(?i)^chinese.*simplified'             { return 'zh-CN' }
        '(?i)^chinese.*traditional'            { return 'zh-TW' }
        '(?i)^(brazilian portuguese|portuguese \(brazil\))$' { return 'pt-BR' }
        '(?i)^portuguese( \(portugal\))?$'     { return 'pt-PT' }
        '(?i)^spanish \(mexico\)$'             { return 'es-MX' }
        '(?i)^serbian latin$'                  { return 'sr-Latn-RS' }
    }

    # Otherwise resolve the language name to its neutral culture and take that culture's default region
    # (e.g. French -> fr -> fr-FR), which matches how Microsoft names its media.
    $Neutral = [System.Globalization.CultureInfo]::GetCultures('NeutralCultures') |
        Where-Object { $_.EnglishName -eq $Name } | Select-Object -First 1
    if ($Neutral) {
        try { return [System.Globalization.CultureInfo]::CreateSpecificCulture($Neutral.Name).Name } catch { }
    }

    Write-HostTimestamp "  Could not map the language '$Name' to a Media Creation Tool locale code, so en-US is used. Override it with -MctLangCode." -ForegroundColor Yellow
    return 'en-US'
}

# Fallback for when Fido cannot get a link (usually because Microsoft's anti-bot check blocked this IP):
# downloads Microsoft's own Media Creation Tool and runs it. MCT has no switch to choose ISO output or a
# target path, so it cannot be driven headlessly - the user clicks through the wizard and saves the ISO
# into the download folder, which this function then picks up. Returns the ISO path, or $null.
function Get-IsoViaMct {
    param(
        [Parameter(Mandatory)][string]$Version,        # 10 or 11
        [Parameter(Mandatory)][string]$Language,
        [Parameter(Mandatory)][string]$Architecture,
        [Parameter(Mandatory)][string]$DownloadDir
    )

    # Microsoft's permanent fwlinks for the Media Creation Tool on the software-download pages.
    $Url = if ($MctUrl) { $MctUrl } elseif ($Version -eq '10') { 'https://go.microsoft.com/fwlink/?LinkId=691209' } else { 'https://go.microsoft.com/fwlink/?linkid=2156295' }
    if (-not (Test-MicrosoftDownloadUrl -Url $Url)) {
        Write-HostTimestamp "  The Media Creation Tool URL is not an official Microsoft URL. Refusing to download it: $Url" -ForegroundColor Red
        return $null
    }

    $Mct = Join-Path -Path $DownloadDir -ChildPath "MediaCreationTool_$(Get-Date -Format 'yyyyMMdd_HHmmss').exe"
    Write-HostTimestamp '  Downloading the Media Creation Tool from Microsoft...'
    if (-not (Get-FileDownload -Url $Url -Destination $Mct)) {
        Write-HostTimestamp '  Could not download the Media Creation Tool.' -ForegroundColor Red
        return $null
    }

    # Unlike Fido and oscdimg, MCT is Authenticode signed, so require a valid Microsoft signature.
    $Signature = Get-AuthenticodeSignature -LiteralPath $Mct -ErrorAction SilentlyContinue
    if ($Signature.Status -ne 'Valid' -or $Signature.SignerCertificate.Subject -notmatch '(?i)O=Microsoft Corporation') {
        Write-HostTimestamp "  The downloaded Media Creation Tool is not validly signed by Microsoft (status: $($Signature.Status)). Discarding it." -ForegroundColor Red
        Remove-Item -LiteralPath $Mct -Force -ErrorAction SilentlyContinue
        return $null
    }
    Write-HostTimestamp '  Verified the Media Creation Tool''s Microsoft signature.' -ForegroundColor Green

    $MctArch = switch ($Architecture) { 'arm64' { 'ARM64' } 'x86' { 'x86' } default { 'x64' } }
    $LangCode = Get-MctLanguageCode -Name $Language
    # Driving MCT with its channel/edition switches puts it in the "enter your product key" flow, so the
    # plain wizard is used unless -MctPreselect asks for the pre-filled one.
    $MctArgs = @('/Eula', 'Accept')
    if ($MctPreselect) {
        $MctArgs += @('/Retail', '/MediaArch', $MctArch, '/MediaLangCode', $LangCode)
        if ($MctEdition) { $MctArgs += @('/MediaEdition', $MctEdition) }
    }

    Write-Host ''
    if ($MctPreselect) {
        Write-HostLog 'The Media Creation Tool is about to open with your choices pre-selected:' -ForegroundColor Cyan
        Write-HostLog "  Windows $Version, $MctArch, $LangCode, $(if ($MctEdition) { $MctEdition } else { 'all editions' })"
        Write-Host ''
        Write-HostLog 'If it asks for a product key, enter one of Microsoft''s published generic edition-selection' -ForegroundColor Yellow
        Write-HostLog 'keys (Pro is VK7JG-NPHTM-C97JM-9MPGT-3V66T), or re-run without -MctPreselect to get the' -ForegroundColor Yellow
        Write-HostLog 'ordinary wizard, which never asks for one.' -ForegroundColor Yellow
        Write-Host ''
    }
    else {
        Write-HostLog 'The Media Creation Tool is about to open. Asked for these in its window:' -ForegroundColor Cyan
        Write-HostLog "  Windows $Version, $MctArch, $LangCode, all editions"
        Write-Host ''
    }
    Write-HostLog 'It cannot be automated any further - Microsoft provides no switch to pick ISO output or a' -ForegroundColor Yellow
    Write-HostLog 'save location - so in its window please:' -ForegroundColor Yellow
    Write-HostLog '  1. Accept the licence terms if prompted.'
    Write-HostLog '  2. Choose "Create installation media (USB flash drive, DVD, or ISO file) for another PC".'
    Write-HostLog "  3. Set the language and architecture ($LangCode, $MctArch), or leave the recommended options ticked."
    Write-HostLog '  4. Choose "ISO file".'
    Write-HostLog "  5. Save it into this folder: $DownloadDir" -ForegroundColor Green
    Write-HostLog '  6. Let the download finish, then click Finish.'
    Write-Host ''
    Write-HostLog 'This script waits until the Media Creation Tool closes, then continues on its own.' -ForegroundColor Cyan
    Write-Host ''
    if ($Unattended -or $SkipInteractive) {
        Write-HostTimestamp '  Note: the Media Creation Tool has no unattended ISO mode, so this step needs someone at the keyboard.' -ForegroundColor Yellow
    }

    $Existing = @(Get-ChildItem -Path $DownloadDir -Filter '*.iso' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    try {
        Write-HostTimestamp '  Waiting for the Media Creation Tool to finish...'
        Start-Process -FilePath $Mct -ArgumentList $MctArgs -Wait -ErrorAction Stop | Out-Null
    }
    catch {
        Write-HostTimestamp "  The Media Creation Tool could not be started: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
    finally {
        Remove-Item -LiteralPath $Mct -Force -ErrorAction SilentlyContinue
    }

    # Prefer an ISO that was not there before MCT ran, otherwise take the largest one in the folder.
    $Iso = Get-ChildItem -Path $DownloadDir -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 3GB -and $Existing -notcontains $_.FullName } |
        Sort-Object -Property LastWriteTime -Descending | Select-Object -First 1
    if (-not $Iso) {
        $Iso = Get-ChildItem -Path $DownloadDir -Filter '*.iso' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -gt 3GB } | Sort-Object -Property Length -Descending | Select-Object -First 1
    }
    if ($Iso) {
        Write-HostTimestamp "  Found the ISO the Media Creation Tool produced: $($Iso.FullName) ($([math]::Round($Iso.Length / 1GB, 2)) GB)" -ForegroundColor Green
        return $Iso.FullName
    }

    Write-HostTimestamp "  No ISO turned up in $DownloadDir." -ForegroundColor Yellow
    if ($Unattended -or $SkipInteractive) { return $null }
    $Answer = Read-Host 'If you saved it somewhere else, enter the full path to the ISO now (or press Enter to cancel)'
    if ($Answer -and (Test-Path -LiteralPath $Answer.Trim('"'))) { return (Resolve-Path -LiteralPath $Answer.Trim('"')).Path }
    return $null
}

# Picks the Windows ISO out of a folder: by default the most recently modified .iso over 3 GB, so a fresh
# drop-in wins over an older one sitting next to it; -Largest instead picks by size, e.g. to prefer a full
# retail image over a smaller trial ISO with a newer timestamp. Anything under 3 GB is skipped so driver
# discs and other small images sharing the folder are ignored. Not recursive, because an ISO library is
# usually one folder deep and walking a whole drive to guess would be worse than being told.
function Find-SourceIso {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(HelpMessage = 'Pick the largest .iso instead of the most recently modified one')]
        [switch]$Largest
    )
    $Candidates = Get-ChildItem -LiteralPath $Directory -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 3GB }
    if ($Largest) {
        return ($Candidates | Sort-Object -Property Length -Descending | Select-Object -First 1)
    }
    return ($Candidates | Sort-Object -Property LastWriteTime -Descending | Select-Object -First 1)
}
#endregion

#region Identifying the media
# The media's installation language. DISM's image object has no DefaultLanguage property (it exposes a
# Languages list plus DefaultLanguageIndex, and that list is often empty on Microsoft media), so
# sources\lang.ini, which Setup itself reads, is the fallback. Returns a culture name or $null.
function Get-MediaLanguage {
    param(
        $ImageInfo,
        [string]$MediaRoot
    )

    if ($ImageInfo -and $ImageInfo.Languages -and $ImageInfo.Languages.Count -gt 0) {
        $Index = [int]$ImageInfo.DefaultLanguageIndex
        if ($Index -lt 0 -or $Index -ge $ImageInfo.Languages.Count) { $Index = 0 }
        $Lang = "$($ImageInfo.Languages[$Index])".Trim()
        if ($Lang) { return $Lang }
    }

    if ($MediaRoot) {
        $LangIni = Join-Path -Path $MediaRoot -ChildPath 'sources\lang.ini'
        if (Test-Path -LiteralPath $LangIni -PathType Leaf) {
            $InSection = $false
            foreach ($Line in (Get-Content -LiteralPath $LangIni -ErrorAction SilentlyContinue)) {
                $Trimmed = $Line.Trim()
                if ($Trimmed -match '^\[(.+)\]$') { $InSection = ($Matches[1] -eq 'Available UI Languages'); continue }
                if ($InSection -and $Trimmed -match '^([A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})+)\s*=') { return $Matches[1] }
            }
        }
    }
    return $null
}

# Maps a Windows build number to its marketing feature-update name (used to build catalog search queries).
function Get-FeatureUpdateName {
    param([Parameter(Mandatory)][int]$Build)
    switch ($Build) {
        26300  { '26H2'; break }
        26200  { '25H2'; break }
        26100  { '24H2'; break }   # also Windows Server 2025
        25398  { '23H2'; break }   # Windows Server, version 23H2
        22631  { '23H2'; break }
        22621  { '22H2'; break }
        22000  { '21H2'; break }
        20348  { '21H2'; break }   # Windows Server 2022
        19045  { '22H2'; break }   # Windows 10
        19044  { '21H2'; break }   # Windows 10
        # 2004, 20H2 and 21H1 share one code base with 21H2 and 22H2 and take the same cumulative update. They
        # are no longer serviced under their own names, while 21H2 is for as long as LTSC 2021 is supported,
        # and LTSC 2021 media reports 19041 here even though it identifies itself as 21H2.
        { $_ -in 19041, 19042, 19043 } { '21H2'; break }
        17763  { '1809'; break }   # Windows Server 2019 / Windows 10 1809
        14393  { '1607'; break }   # Windows Server 2016
        default { $null }
    }
}

# The table above can only know releases that existed when this script was last touched, and every catalog
# query is built from its answer. The image does not have that problem: Setup records the marketing name in
# the offline SOFTWARE hive as DisplayVersion, so media from a release nobody has heard of yet still says
# what it is. That costs a read-only mount, which is why it is a fallback and not the first move.
function Resolve-FeatureUpdateName {
    param(
        [Parameter(Mandatory)][int]$Build,
        [string]$WimPath
    )

    $Known = Get-FeatureUpdateName -Build $Build
    if ($Known) { return $Known }
    # Nothing before Windows 10 records DisplayVersion, and those releases are all in the table already.
    if ($Build -lt 10240) { return $null }
    if (-not $WimPath -or -not (Test-Path -LiteralPath $WimPath)) { return $null }

    # Not "newer", because a build the table skipped can be older than everything in it.
    Write-HostTimestamp "  Build $Build has no release name in this script's list, so the image is being asked directly. This takes a few minutes..." -ForegroundColor Yellow
    $BuildString = Get-WimBuildViaMount -WimPath $WimPath
    # Get-MountedImageBuild appends the hive's DisplayVersion in brackets, e.g. "10.0.26200.9168 (25H2)".
    if ("$BuildString" -match '\(\s*(\d{2}H\d|\d{4})\s*\)') {
        $Name = $Matches[1].ToUpperInvariant()
        Write-HostTimestamp "  The image identifies itself as $Name, so that is what the Microsoft Update Catalog will be asked for." -ForegroundColor Green
        return $Name
    }
    Write-HostTimestamp '  The image does not record a release name either, so the catalog search cannot be narrowed by version.' -ForegroundColor Yellow
    return $null
}

# The product wording the Microsoft Update Catalog uses in update titles, e.g. "Windows 11 Version 25H2".
# Microsoft stopped naming Server media after its year with Server 2022, so anything newer than Server
# 2019 is listed as "Microsoft server operating system version <feature update>" instead.
function Get-CatalogProductQuery {
    param([string]$FeatureUpdate)

    if (-not $script:EffectiveServer) {
        return "Windows $script:EffectiveWindowsVersion$(if ($FeatureUpdate) { " Version $FeatureUpdate" })"
    }
    switch ($FeatureUpdate) {
        '1607' { return 'Windows Server 2016' }
        '1809' { return 'Windows Server 2019' }
    }
    return "Microsoft server operating system$(if ($FeatureUpdate) { " version $FeatureUpdate" })"
}

# Marketing release name for a Windows Server build, used in the output ISO file name. Server images
# carry no branding of their own beyond the build number.
function Get-ServerReleaseName {
    param([int]$Build)
    switch ($Build) {
        26100  { 'WinSrv2025'; break }
        25398  { 'WinSrv23H2'; break }
        20348  { 'WinSrv2022'; break }
        17763  { 'WinSrv2019'; break }
        14393  { 'WinSrv2016'; break }
        default { 'WinSrv' }
    }
}

#endregion

#region Microsoft Update Catalog helpers
# The Microsoft Update Catalog (catalog.update.microsoft.com) has no public API, so these functions use
# the same technique the community relies on: fetch the search results page and parse it, then POST to the
# download dialog to obtain the direct package URL. Every resolved URL is validated to be a Microsoft host
# before it is downloaded.

# Searches the catalog and returns matching updates as PSCustomObjects (Guid, Title, LastUpdated, SizeMB).
function Search-UpdateCatalog {
    param([Parameter(Mandatory)][string]$Query)

    $EncodedQuery = [System.Uri]::EscapeDataString($Query)
    $SearchUrl = "https://www.catalog.update.microsoft.com/Search.aspx?q=$EncodedQuery"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    try {
        $Response = Invoke-WebRequest -Uri $SearchUrl -UseBasicParsing -ErrorAction Stop
    }
    catch {
        Write-HostTimestamp "  Could not query the Microsoft Update Catalog: $($_.Exception.Message)" -ForegroundColor Yellow
        return @()
    }

    $Html = $Response.Content
    $Results = New-Object System.Collections.Generic.List[object]

    # The catalog renders each result as an anchor  <a id='<GUID>_link' ...>Title</a>  (note the SINGLE
    # quotes), and its column values live in separate cells whose ids follow the pattern
    # "<GUID>_C<col>_R<row>" - C1=Title, C3=Classification, C4=Last Updated, C6=Size. We find every result
    # by its "_link" anchor, then read that GUID's date/size/classification cells by id.
    $LinkMatches = [regex]::Matches($Html, "(?s)id=['`"]([0-9a-fA-F-]{36})_link['`"][^>]*>(.*?)</a>")
    foreach ($Link in $LinkMatches) {
        $Guid = $Link.Groups[1].Value
        $Title = [System.Net.WebUtility]::HtmlDecode((([regex]::Replace($Link.Groups[2].Value, '<[^>]+>', ' ')).Trim() -replace '\s+', ' '))
        $EscGuid = [regex]::Escape($Guid)

        # Helper to read the visible text of a specific column cell for this GUID.
        $GetCell = {
            param([int]$Col)
            $M = [regex]::Match($Html, "(?s)id=`"${EscGuid}_C${Col}_R\d+`"[^>]*>(.*?)</td>")
            if ($M.Success) {
                return [System.Net.WebUtility]::HtmlDecode((([regex]::Replace($M.Groups[1].Value, '<[^>]+>', ' ')).Trim() -replace '\s+', ' '))
            }
            return $null
        }

        $Classification = & $GetCell 3
        $DateText = & $GetCell 4
        $SizeText = & $GetCell 6

        $LastUpdated = $null
        if ($DateText -and $DateText -match '(\d{1,2}/\d{1,2}/\d{4})') {
            # The catalog always renders this column as US M/d/yyyy, so parsing it under the caller's
            # culture (e.g. en-GB reads d/M/yyyy) silently swaps day and month for two-digit days.
            $Parsed = [datetime]::MinValue
            if ([datetime]::TryParseExact($Matches[1], 'M/d/yyyy', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$Parsed)) {
                $LastUpdated = $Parsed
            }
        }

        $SizeMB = $null
        if ($SizeText -and $SizeText -match '([\d.,]+)\s*(KB|MB|GB)') {
            $Value = [double]($Matches[1] -replace ',', '')
            $SizeMB = switch ($Matches[2]) {
                'KB' { [math]::Round($Value / 1024, 2) }
                'MB' { $Value }
                'GB' { [math]::Round($Value * 1024, 2) }
            }
        }

        $Results.Add([PSCustomObject]@{
            Guid           = $Guid
            Title          = $Title
            Classification = $Classification
            LastUpdated    = $LastUpdated
            SizeMB         = $SizeMB
        })
    }

    return $Results
}

# Resolves the direct download URL(s) for a catalog update GUID by POSTing to the download dialog.
function Get-UpdateCatalogDownloadUrl {
    param([Parameter(Mandatory)][string]$Guid)

    $DialogUrl = 'https://www.catalog.update.microsoft.com/DownloadDialog.aspx'
    $Body = "updateIDs=[{`"size`":0,`"languages`":`"`",`"uidInfo`":`"$Guid`",`"updateID`":`"$Guid`"}]&updateIDsBlockedForImport=&wsusApiPresent=&contentImport=&sqlserverImport=&updateID=$Guid"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    try {
        $Response = Invoke-WebRequest -Uri $DialogUrl -Method Post -Body $Body -ContentType 'application/x-www-form-urlencoded' -UseBasicParsing -ErrorAction Stop
    }
    catch {
        Write-HostTimestamp "  Could not resolve the download link for $Guid : $($_.Exception.Message)" -ForegroundColor Yellow
        return @()
    }

    # The dialog echoes the direct file URLs in JavaScript: downloadInformation[0].files[0].url = '...';
    $Urls = [regex]::Matches($Response.Content, "downloadInformation\[\d+\]\.files\[\d+\]\.url\s*=\s*'([^']+)'") |
        ForEach-Object { $_.Groups[1].Value } |
        Where-Object { $_ } |
        Select-Object -Unique

    return @($Urls)
}

# Looks up which OS build(s) a KB article delivers, from the title of its Microsoft support page - e.g.
# "July 8, 2025-KB5062553 (OS Builds 26100.4652 and 26200.4652)". The Update Catalog itself never states
# the resulting build, and this is the only cheap way to know it BEFORE downloading a multi-GB package.
# Returns a hashtable of build -> UBR, or $null if the page could not be read or parsed.
function Get-KbTargetBuilds {
    param([Parameter(Mandatory)][string]$KbNumber)

    try {
        $Response = Invoke-WebRequest -Uri "https://support.microsoft.com/help/$KbNumber" -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    }
    catch { return $null }

    $Title = if ("$($Response.Content)" -match '(?is)<title>(.*?)</title>') { $Matches[1] } else { '' }
    if ($Title -notmatch '(?i)OS Build') { return $null }

    $Builds = @{}
    foreach ($M in [regex]::Matches($Title, '\b(\d{5})\.(\d{1,5})\b')) {
        $Builds[[int]$M.Groups[1].Value] = [int]$M.Groups[2].Value
    }
    if ($Builds.Count -eq 0) { return $null }
    return $Builds
}

function Test-IsHotpatchBaseline {
    param([Parameter(Mandatory)][object]$Entry)
    # Microsoft's planned baseline months, for when its calendar cannot be read. The month in the title wins,
    # because a re-released package gets a newer LastUpdated.
    if ("$($Entry.Title)" -match '^\d{4}-(\d{2})\b') { $Month = [int]$Matches[1] }
    elseif ($Entry.LastUpdated) { $Month = ([datetime]$Entry.LastUpdated).Month }
    else { return $false }
    return (@(1, 4, 7, 10) -contains $Month)
}

# Reads the newest baseline that has a KB out of the hotpatch calendar's HTML. Later months are listed before
# they ship with an empty KB cell, so those rows drop out on their own.
function ConvertFrom-HotpatchCalendar {
    param([string]$Html)

    $Baselines = foreach ($Row in [regex]::Matches("$Html", '(?is)<tr\b.*?</tr>')) {
        $Cells = @([regex]::Matches($Row.Value, '(?is)<td\b[^>]*>(.*?)</td>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', '').Trim() })
        if (-not ($Cells | Where-Object { $_ -match '(?i)^baseline' })) { continue }
        $Release = $Cells | Where-Object { $_ -match '^20\d{2}\.\d{2}\b' } | Select-Object -First 1
        $Kb = $Cells | Where-Object { $_ -match '(?i)^KB\d{6,}$' } | Select-Object -First 1
        if ($Release -and $Kb) {
            [pscustomobject]@{ Release = $Release.Substring(0, 7); Kb = $Kb.Substring(2) }
        }
    }
    return ($Baselines | Sort-Object -Property Release -Descending | Select-Object -First 1)
}

# Asks Microsoft's hotpatch calendar for the latest baseline, because the Update Catalog does not mark
# baselines and Microsoft adds extra ones outside the planned months. Windows 11 24H2 and later share these
# KBs, so one page serves them all. The answer is kept for the run, including a failure, so the warning
# appears once. Returns $null when the page cannot be read or has stopped being kept up to date.
function Get-HotpatchBaselineKb {
    param([string]$Url = 'https://support.microsoft.com/en-us/servicing/os/hotpatch/windows-11/2025/release-notes-for-hotpatch-on-windows-11-enterprise-version-25h2')

    if ($script:HotpatchBaselineChecked) { return $script:HotpatchBaseline }
    $script:HotpatchBaselineChecked = $true
    $script:HotpatchBaseline = $null

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $Baseline = ConvertFrom-HotpatchCalendar -Html (Invoke-WebRequest -Uri $Url -UseBasicParsing -ErrorAction Stop).Content
    }
    catch {
        Write-HostTimestamp "  Could not read Microsoft's hotpatch calendar: $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
    if (-not $Baseline) {
        Write-HostTimestamp "  Microsoft's hotpatch calendar was read, but no baseline could be found in it." -ForegroundColor Yellow
        return $null
    }

    # Baselines are never more than three months apart, so anything older means the page is no longer current.
    $Now = Get-Date
    $AgeInMonths = (($Now.Year * 12) + $Now.Month) - (([int]$Baseline.Release.Substring(0, 4) * 12) + [int]$Baseline.Release.Substring(5, 2))
    if ($AgeInMonths -gt 4) {
        Write-HostTimestamp "  The newest baseline in Microsoft's hotpatch calendar is $($Baseline.Release), which is too old to trust." -ForegroundColor Yellow
        return $null
    }

    Write-HostTimestamp "  Microsoft's hotpatch calendar names KB$($Baseline.Kb) ($($Baseline.Release)) as the latest baseline."
    $script:HotpatchBaseline = $Baseline
    return $Baseline
}

# Narrows catalog results to the hotpatch baseline. The calendar's KB is searched for directly, since the
# general query only returns 25 rows. Without one, the newest security update from a planned month is the best
# guess. "Security Updates" keeps out-of-band releases out, and the warning says the choice is unconfirmed.
function Select-HotpatchBaselineEntry {
    param(
        [Parameter(Mandatory)][string]$Query,
        [object[]]$Candidates,
        [string]$TitleInclude,
        [string]$TitleExclude
    )

    $Baseline = Get-HotpatchBaselineKb
    if ($Baseline) {
        $Exact = @(Search-UpdateCatalog -Query "$Query KB$($Baseline.Kb)" | Where-Object { $_.Title -match "(?i)\bKB$($Baseline.Kb)\b" })
        if ($TitleInclude) { $Exact = @($Exact | Where-Object { $_.Title -match $TitleInclude }) }
        if ($TitleExclude) { $Exact = @($Exact | Where-Object { $_.Title -notmatch $TitleExclude }) }
        if ($Exact.Count -gt 0) { return $Exact }
        Write-HostTimestamp "  The catalog has no KB$($Baseline.Kb) for this release." -ForegroundColor Yellow
    }

    Write-HostTimestamp '  WARNING: the baseline could not be confirmed, so the newest security update from January, April, July or October is being used. A baseline Microsoft added outside those months would be missed.' -ForegroundColor Yellow
    return @($Candidates | Where-Object { $_.Classification -eq 'Security Updates' -and (Test-IsHotpatchBaseline -Entry $_) })
}

# The newest cumulative update DISM can integrate into an offline image of this build, or $null for no limit.
# Once a release leaves support, its cumulative updates carry an Extended Security Updates step that refuses an
# offline image: it logs "ESU: Offline is not supported" and DISM then calls the image unserviceable. The last
# update before ESU is the last one that goes in, so the catalog is capped there and the newer updates install
# once Windows is running. Any LCU lookup that must agree with the download step (the build stamp, the recovery
# ISO's Safe OS bound) applies the same cap. Adding a release that reaches end of support is one row here.
#
# - 19041-19045, Windows 10 2004-22H2 including LTSC 2021: confirmed. Every update from November 2025 fails
#   offline, which public reports and an LTSC 2021 build here both show.
#
# Every other row is expected, not confirmed. Windows 7, Server 2008 and Windows 10 ESU updates all refused offline
# images, and each release's are expected to do the same. Each cutoff is the end of the month in which the media
# leaves support for a paid ESU program, because that month's Patch Tuesday update is the last before ESU. A row
# can apply to Server media only, client media only, or both (Media = 'Server', 'Client' or 'Any'). Once the first
# update after a cutoff has been tried offline (supplied with -UpdatePath, which skips the catalog), mark its row
# confirmed, or move or remove it if the update installs.
# - 14393, Windows 10 LTSB 2016 (client media): left support for paid ESU on 13 October 2026.
# - 14393, Windows Server 2016 (Server media): leaves support on 12 January 2027, so it keeps getting updates until
#   then. The risk is that LTSB 2016 and Server 2016 install the same update package, and Windows 10 put its ESU
#   step into the update LTSC 2021 shares with 22H2 when 22H2 entered ESU, while LTSC 2021 was still supported. If
#   November 2026's update (KB5131291) refuses an offline Server 2016 image the same way, move this row to October
#   2026. Until then a failure is caught by the ESU check after DISM runs, and that edition ships unupdated.
# - 17763, Windows Server 2019 and Windows 10 LTSC 2019: both leave support on 9 January 2029.
# - 20348, Windows Server 2022: leaves support on 14 October 2031.
# - 26100, Windows Server 2025, which shares the build with Windows 11 24H2 and LTSC 2024: Server 2025 leaves
#   support on 14 November 2034. Windows 11 has no ESU program, so its earlier end dates are not expected to add
#   an ESU step, but Windows 10 22H2 did add one to LTSC 2021's shared update while LTSC 2021 was still supported.
#   If a 26100 update starts refusing offline images before 2034, that is the reason.
# - 25398, Windows Server 23H2, is an Annual Channel release with no ESU, so it has no row.
#
# Returns the row (Release, Cutoff, Confirmed) for this build and kind of media, or $null when it has no cap.
# -Server defaults to what the run detected, so callers only pass it when they know better.
function Get-OfflineLcuCap {
    param(
        [int]$Build,
        [bool]$Server = [bool]$script:EffectiveServer
    )
    $Caps = @(
        @{ First = 19041; Last = 19045; Media = 'Any';    Release = 'Windows 10 2004-22H2'; Cutoff = [datetime]::new(2025, 10, 31); Confirmed = $true }
        @{ First = 14393; Last = 14393; Media = 'Client'; Release = 'Windows 10 LTSB 2016'; Cutoff = [datetime]::new(2026, 10, 31); Confirmed = $false }
        @{ First = 14393; Last = 14393; Media = 'Server'; Release = 'Windows Server 2016';  Cutoff = [datetime]::new(2027, 1, 31);  Confirmed = $false }
        @{ First = 17763; Last = 17763; Media = 'Any';    Release = 'Windows Server 2019';  Cutoff = [datetime]::new(2029, 1, 31);  Confirmed = $false }
        @{ First = 20348; Last = 20348; Media = 'Any';    Release = 'Windows Server 2022';  Cutoff = [datetime]::new(2031, 10, 31); Confirmed = $false }
        @{ First = 26100; Last = 26100; Media = 'Any';    Release = 'Windows Server 2025';  Cutoff = [datetime]::new(2034, 11, 30); Confirmed = $false }
    )
    $Kind = if ($Server) { 'Server' } else { 'Client' }
    foreach ($Row in $Caps) {
        if ($Build -ge $Row.First -and $Build -le $Row.Last -and $Row.Media -in 'Any', $Kind) { return $Row }
    }
    return $null
}

# -IgnoreOfflineUpdateCap turns the cap off, so the catalog's newest update is chosen as if there were none. The
# cap still exists for the note below, which warns that the run is past it.
function Get-OfflineLcuCutoff {
    param(
        [int]$Build,
        [bool]$Server = [bool]$script:EffectiveServer,
        [bool]$Ignore = [bool]$script:IgnoreOfflineUpdateCap
    )
    if ($Ignore) { return $null }
    $Cap = Get-OfflineLcuCap -Build $Build -Server $Server
    if ($Cap) { return $Cap.Cutoff }
    return $null
}

# What a run says and records about the cap, or $null while it changes nothing. Before the cutoff has passed no
# update newer than it exists, so a cap is only worth mentioning once it can actually hold one back. A cap that
# has not been confirmed says so, so nobody reading the log or the ISO's record mistakes a prediction for a fact.
# An ignored cap is a warning instead, recorded as Ignored, so an ISO that fails or ships unupdated says why.
function Get-OfflineLcuCapNote {
    param(
        [int]$Build,
        [datetime]$Now = (Get-Date),
        [bool]$Server = [bool]$script:EffectiveServer,
        [bool]$Ignore = [bool]$script:IgnoreOfflineUpdateCap
    )
    $Cap = Get-OfflineLcuCap -Build $Build -Server $Server
    if (-not $Cap -or $Now -le $Cap.Cutoff) { return $null }
    $Month = $Cap.Cutoff.ToString('MMMM yyyy', [System.Globalization.CultureInfo]::InvariantCulture)
    $Message =
        if ($Ignore) {
            "WARNING: -IgnoreOfflineUpdateCap is set, so build $Build ($($Cap.Release)) is not capped at the $Month cumulative update and a newer one may be chosen. Updates after $Month are Extended Security Updates, which $(if ($Cap.Confirmed) { 'refuse' } else { 'are expected to refuse' }) an offline image. This will likely break the build: DISM fails on that update and the edition ships without it. The script has no workaround for ESU updates offline."
        }
        elseif ($Cap.Confirmed) {
            "Build $Build ($($Cap.Release)) is capped at the $Month cumulative update. Later ones carry an Extended Security Updates step that refuses to run on an offline image, so Windows installs them after setup."
        }
        else {
            "Build $Build ($($Cap.Release)) is capped at the $Month cumulative update. Later ones are Extended Security Updates, which are expected to refuse an offline image, but this has not been confirmed yet. Windows installs them after setup on a machine enrolled in ESU. To try a newer one offline, supply it with -UpdatePath."
        }
    $Status =
        if ($Ignore) { 'Ignored' }
        elseif ($Cap.Confirmed) { 'Confirmed' }
        else { 'Expected' }
    $Reason =
        if ($Ignore) { 'Cap turned off with -IgnoreOfflineUpdateCap, so a later Extended Security Update may have been chosen' }
        elseif ($Cap.Confirmed) { 'Later cumulative updates refuse an offline image (Extended Security Updates)' }
        else { 'Later cumulative updates are expected to refuse an offline image (Extended Security Updates), not yet confirmed' }
    return [pscustomobject]@{
        Message = $Message
        Ignored = $Ignore
        Record  = [ordered]@{
            Release   = $Cap.Release
            NotAfter  = $Cap.Cutoff.ToString('yyyy-MM', [System.Globalization.CultureInfo]::InvariantCulture)
            Status    = $Status
            Reason    = $Reason
        }
    }
}

# Logs the cap note once per run, however many steps look the cap up, and keeps the record for the ISO and the
# build stamp.
function Write-OfflineLcuCapNote {
    param(
        [int]$Build,
        [datetime]$Now = (Get-Date),
        [bool]$Server = [bool]$script:EffectiveServer
    )
    $Note = Get-OfflineLcuCapNote -Build $Build -Now $Now -Server $Server
    if (-not $Note) { return }
    $script:OfflineLcuCapRecord = $Note.Record
    if ($script:OfflineLcuCapNoted -eq $Build) { return }
    $script:OfflineLcuCapNoted = $Build
    if ($Note.Ignored) { Write-HostTimestamp "  $($Note.Message)" -ForegroundColor Yellow }
    else { Write-HostTimestamp "  $($Note.Message)" }
}

# A catalog search returns only its 25 newest matches, so one bounded by an older date can come back with
# nothing old enough. When even the oldest result is newer than the bound, the search is asked again with the
# bound's month in front ("2025-10 Cumulative Update for ..."), which returns the months around it, and the two
# result sets are merged for the caller's -NotAfter filter to choose from.
function Search-UpdateCatalogUpTo {
    param(
        [Parameter(Mandatory)][string]$Query,
        $NotAfter
    )
    $Results = @(Search-UpdateCatalog -Query $Query)
    if (-not $NotAfter -or $Results.Count -eq 0) { return $Results }
    $Dated = @($Results | Where-Object { $_.LastUpdated } | ForEach-Object { [datetime]$_.LastUpdated })
    if ($Dated.Count -gt 0 -and ($Dated | Measure-Object -Minimum).Minimum -le [datetime]$NotAfter) { return $Results }
    $Month = ([datetime]$NotAfter).ToString('yyyy-MM', [System.Globalization.CultureInfo]::InvariantCulture)
    $Older = @(Search-UpdateCatalog -Query "$Month $Query")
    $Seen = @{}
    return @(@($Results) + @($Older) | Where-Object { $Key = "$($_.Guid)|$($_.Title)"; if ($Seen.ContainsKey($Key)) { $false } else { $Seen[$Key] = $true; $true } })
}

# Titles a cumulative update search turns up that are not the LCU for this media: .NET and Dynamic Updates
# (including the "Dynamic Cumulative Update" twin of each LCU), and for client media the Server LCU of the same
# version, which the "21H2" query returns too and which can carry a later date than the Windows 10 one.
function Get-LcuTitleExclude {
    if ($script:EffectiveServer) { return '(?i)\.net|dynamic (cumulative )?update' }
    return '(?i)\.net|dynamic (cumulative )?update|server operating system'
}

# Which Dynamic Update a catalog entry is: 'SafeOS', 'Setup' or $null. Windows 11 says so in the title, but Windows
# 10 and Server title both kinds plain "Dynamic Update", and size cannot tell them apart (in July 2025 the Windows 10
# Safe OS update was the smaller of the two). The entry's catalog details page can: its description reads
# "ComponentUpdate:" for a Safe OS update and "SetupUpdate:" for a Setup one, matching what the KB support pages
# call them. The support pages themselves refuse Windows PowerShell after its first request, so they are not used.
# Read once per entry per run.
function Get-DynamicUpdateKind {
    param($Entry)
    $Title = "$($Entry.Title)"
    if ($Title -match '(?i)safe os dynamic update') { return 'SafeOS' }
    if ($Title -match '(?i)setup dynamic update') { return 'Setup' }
    if ($Title -notmatch '(?i)\bdynamic update\b' -or -not $Entry.Guid) { return $null }
    $Guid = "$($Entry.Guid)"
    if (-not $script:DynamicUpdateKindCache) { $script:DynamicUpdateKindCache = @{} }
    if ($script:DynamicUpdateKindCache.ContainsKey($Guid)) { return $script:DynamicUpdateKindCache[$Guid] }
    $Kind = $null
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try {
        $Page = Invoke-WebRequest -Uri "https://www.catalog.update.microsoft.com/ScopedViewInline.aspx?updateid=$([System.Uri]::EscapeDataString($Guid))" -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
        if ("$($Page.Content)" -match '(?s)id="ScopedViewHandler_desc"[^>]*>(.*?)</span>') {
            $Description = $Matches[1]
            if ($Description -match '(?i)\bComponentUpdate\b|recovery environment') { $Kind = 'SafeOS' }
            elseif ($Description -match '(?i)\bSetupUpdate\b|setup binaries') { $Kind = 'Setup' }
        }
        if (-not $Kind) { Write-HostTimestamp "  The catalog does not say which Dynamic Update '$Title' is, so it is passed over." -ForegroundColor DarkYellow }
    }
    catch { Write-HostTimestamp "  Could not read the catalog details for '$Title' to tell which Dynamic Update it is, so it is passed over." -ForegroundColor DarkYellow }
    $script:DynamicUpdateKindCache[$Guid] = $Kind
    return $Kind
}

# The newest of a set of catalog entries that is the wanted kind of Dynamic Update. Walks them newest first and
# stops at the first match, so at most a few support pages are read.
function Select-DynamicUpdateEntry {
    param(
        [object[]]$Candidates,
        [Parameter(Mandatory)][ValidateSet('SafeOS', 'Setup')][string]$Kind
    )
    $Sorted = @($Candidates | Sort-Object -Property @{ Expression = { $_.LastUpdated }; Descending = $true }, @{ Expression = { $_.SizeMB }; Descending = $true })
    foreach ($Entry in $Sorted) {
        if ((Get-DynamicUpdateKind -Entry $Entry) -eq $Kind) { return $Entry }
    }
    return $null
}

# The catalog search for a Dynamic Update of this media: the query, and a title pattern that holds the result to
# this product and architecture. The search matches words loosely, so a Windows 10 22H2 query also returns the
# Windows 11 22H2 and Server 21H2 Dynamic Updates; titles write "Windows 11, version 24H2" where the product says
# "Windows 11 Version 24H2", so spaces in the product match a comma too.
function Get-DynamicUpdateSearch {
    param(
        [Parameter(Mandatory)][string]$Product,
        [Parameter(Mandatory)][string]$CatalogArch
    )
    $ProductPattern = (($Product -split '\s+') | ForEach-Object { [regex]::Escape($_) }) -join '[\s,]+'
    return @{
        Query        = "Dynamic Update $Product $CatalogArch"
        TitleInclude = "(?i)dynamic update for $ProductPattern\b.*\b$([regex]::Escape($CatalogArch))-based"
    }
}

# Finds the newest cumulative update in the catalog for a given search query, downloads it to the download
# folder, and returns the local .msu path (or $null on failure). Preview releases are left out unless
# -AllowPreview says otherwise.
function Get-LatestCatalogPackage {
    param(
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string]$DownloadDir,
        [string]$TitleInclude,   # regex the title MUST match (e.g. cumulative update wording)
        [string]$TitleExclude,   # regex the title must NOT match (e.g. ".net", "dynamic")
        [switch]$AllowPreview,
        [int]$CurrentBuild,      # OS build already in the image - set to enable the up-to-date check
        [int]$CurrentUbr,        # UBR from the WIM header, trusted unless -VerifyPatchLevel is set
        [string]$VerifyWimPath,  # WIM to read the real UBR out of when the header is not trusted
        [switch]$VerifyPatchLevel,
        [switch]$Reapply,        # download and return the package even when the image already has it
        [ref]$AlreadyCurrent,    # receives the image's confirmed build when the update is not needed
        [switch]$BaselineOnly,
        [datetime]$NotAfter,     # optional upper bound - packages released after this date are excluded
        [ref]$SelectedDate,      # receives the selected package's LastUpdated, for bounding a later query by it
        [ValidateSet('SafeOS', 'Setup')][string]$DynamicUpdateKind  # keep only this kind of Dynamic Update
    )

    Write-HostTimestamp "  Searching the Microsoft Update Catalog for: $Query"
    $Results = Search-UpdateCatalogUpTo -Query $Query -NotAfter $(if ($PSBoundParameters.ContainsKey('NotAfter')) { $NotAfter })
    if (-not $Results -or $Results.Count -eq 0) {
        Write-HostTimestamp '  No catalog results were returned for that query.' -ForegroundColor Yellow
        return $null
    }
    Write-HostTimestamp "  Found $($Results.Count) catalog result(s), selecting the best match..."

    # Narrow to the packages we actually want, then take the newest by date (largest as a tie-break).
    $Filtered = $Results
    if ($TitleInclude) { $Filtered = $Filtered | Where-Object { $_.Title -match $TitleInclude } }
    if ($TitleExclude) { $Filtered = $Filtered | Where-Object { $_.Title -notmatch $TitleExclude } }
    if (-not $AllowPreview) { $Filtered = $Filtered | Where-Object { $_.Title -notmatch '(?i)preview' } }
    if ($PSBoundParameters.ContainsKey('NotAfter')) {
        # e.g. keeps the Setup Dynamic Update no newer than the LCU it ships alongside.
        $Filtered = $Filtered | Where-Object { $_.LastUpdated -and ([datetime]$_.LastUpdated) -le $NotAfter }
    }
    if ($DynamicUpdateKind -and $Filtered) { $Filtered = Select-DynamicUpdateEntry -Candidates @($Filtered) -Kind $DynamicUpdateKind }
    if (-not $Filtered) {
        Write-HostTimestamp '  No catalog results matched the expected update type after filtering.' -ForegroundColor Yellow
        return $null
    }
    if ($BaselineOnly) {
        $Filtered = Select-HotpatchBaselineEntry -Query $Query -Candidates @($Filtered) -TitleInclude $TitleInclude -TitleExclude $TitleExclude
        if (-not $Filtered) {
            Write-HostTimestamp '  -BaselineOnly: the catalog results hold no baseline cumulative update.' -ForegroundColor Yellow
            $script:LcuSkippedBaselineOnly = $true
            return $null
        }
    }

    $Selected = $Filtered |
        Sort-Object -Property @{ Expression = { $_.LastUpdated }; Descending = $true }, @{ Expression = { $_.SizeMB }; Descending = $true } |
        Select-Object -First 1
    if (-not $Selected) {
        Write-HostTimestamp '  Could not select a suitable update from the catalog results.' -ForegroundColor Yellow
        return $null
    }

    Write-HostTimestamp "  Selected: $($Selected.Title)$(if ($Selected.LastUpdated) { " (released $(Get-FriendlyDate -Date $Selected.LastUpdated))" })" -ForegroundColor Green
    if ($SelectedDate) { $SelectedDate.Value = $Selected.LastUpdated }

    $PrimaryKb = if ($Selected.Title -match '(?i)KB(\d{6,})') { $Matches[1] } else { $null }

    # If the image is already at (or past) the build this KB delivers, there is nothing to gain from
    # downloading and integrating it - that is the hour-long part of the run.
    if ($CurrentBuild -gt 0 -and $PrimaryKb) {
        # Newer catalog titles carry the build, e.g. "(KB5129195) (26300.9457)", and are there on release day
        # when the support page often is not yet.
        $Targets = @{}
        foreach ($M in [regex]::Matches("$($Selected.Title)", '\((\d{5})\.(\d{1,5})\)')) {
            $Targets[[int]$M.Groups[1].Value] = [int]$M.Groups[2].Value
        }
        if (-not $Targets.ContainsKey($CurrentBuild)) { $Targets = Get-KbTargetBuilds -KbNumber $PrimaryKb }
        $TargetUbr = if ($Targets -and $Targets.ContainsKey($CurrentBuild)) { [int]$Targets[$CurrentBuild] } else { 0 }
        if ($TargetUbr -eq 0) {
            Write-HostTimestamp "  Neither the catalog title nor the KB$PrimaryKb support page says which $CurrentBuild build it delivers, so it cannot be checked against the image and will be integrated." -ForegroundColor Yellow
        }
        # A hive read already paid for this run (an unrecognised release name) is used for free.
        $AlreadyRead = $VerifyWimPath -and $script:WimBuildCache -and $script:WimBuildCache.ContainsKey("$VerifyWimPath|1")
        $CurrentAt = $null
        $HeaderTrusted = $false
        if ($TargetUbr -gt 0 -and $VerifyWimPath -and ($VerifyPatchLevel -or $AlreadyRead)) {
            Write-HostTimestamp "  The media header says $CurrentBuild.$CurrentUbr and KB$PrimaryKb delivers $CurrentBuild.$TargetUbr. Reading the image's real patch level before deciding..."
            $Confirmed = Get-WimBuildViaMount -WimPath $VerifyWimPath
            $ConfirmedUbr = if ("$Confirmed" -match '\b\d+\.\d+\.\d+\.(\d+)') { [int]$Matches[1] } else { 0 }
            if ($ConfirmedUbr -ge $TargetUbr) { $CurrentAt = $Confirmed }
            else { Write-HostTimestamp "  The image is at $(if ($Confirmed) { $Confirmed } else { 'an unknown build' }), so KB$PrimaryKb is needed." -ForegroundColor Yellow }
        }
        elseif ($TargetUbr -gt 0 -and $CurrentUbr -ge $TargetUbr) {
            $CurrentAt = "10.0.$CurrentBuild.$CurrentUbr"
            $HeaderTrusted = $true
        }
        elseif ($TargetUbr -gt 0) {
            Write-HostTimestamp "  The media header says $CurrentBuild.$CurrentUbr and KB$PrimaryKb delivers $CurrentBuild.$TargetUbr, so the update will be integrated."
            Write-HostTimestamp '  If this media is already patched and the header is out of date, -VerifyPatchLevel reads the real level and can skip it.'
        }

        if ($CurrentAt) {
            if (-not $Reapply) {
                Write-HostTimestamp "  The image is already at $CurrentAt and KB$PrimaryKb delivers $CurrentBuild.$TargetUbr, so it adds nothing - skipping the download and the integration." -ForegroundColor Green
                if ($HeaderTrusted) { Write-HostTimestamp '  The header was trusted without mounting the image. Use -VerifyPatchLevel to confirm it against the registry.' }
                if ($AlreadyCurrent) { $AlreadyCurrent.Value = $CurrentAt }
                return $null
            }
            Write-HostTimestamp "  The image is already at $CurrentAt, which includes KB$PrimaryKb, but -ReapplyUpdates was specified, so it is integrated anyway." -ForegroundColor Yellow
            $script:LcuReapplied = $true
        }
    }

    # A single catalog entry can resolve to MULTIPLE .msu files. For Windows 11 24H2/25H2, Microsoft uses
    # "checkpoint cumulative updates": the latest LCU download also includes one or more baseline/checkpoint
    # packages that MUST be integrated first. So download every file the dialog returns and order them so
    # the checkpoint/baseline packages come before the main LCU (identified by the KB in the title).
    $Urls = @(Get-UpdateCatalogDownloadUrl -Guid $Selected.Guid)
    $FileUrls = @($Urls | Where-Object { $_ -match '\.(msu|cab)(\?|$)' })
    if (-not $FileUrls) { $FileUrls = $Urls }
    if (-not $FileUrls -or $FileUrls.Count -eq 0) {
        Write-HostTimestamp '  The catalog did not return a download URL for the selected update.' -ForegroundColor Yellow
        return $null
    }

    # Extracts the numeric KB from a URL/filename for ordering (checkpoints ascending, LCU last).
    $GetKb = { param($Text) if ($Text -match '(?i)kb(\d{6,})') { [int]$Matches[1] } else { 0 } }

    $Downloaded = New-Object System.Collections.Generic.List[object]
    foreach ($Url in $FileUrls) {
        if (-not (Test-MicrosoftDownloadUrl -Url $Url)) {
            $BadHost = try { ([Uri]$Url).Host } catch { '(unparseable)' }
            Write-HostTimestamp "  Skipping a download URL that is not an official Microsoft host (host: $BadHost)." -ForegroundColor Yellow
            continue
        }

        $FileName = $null
        try { $FileName = [System.IO.Path]::GetFileName(([Uri]$Url).AbsolutePath) } catch { }
        if (-not $FileName) { $FileName = "$($Selected.Guid)_$(& $GetKb $Url).msu" }
        $Destination = Join-Path -Path $DownloadDir -ChildPath $FileName

        if ((Test-Path -LiteralPath $Destination) -and -not (Test-UpdatePackageFile -Path $Destination)) {
            Write-HostTimestamp "  The existing copy of $FileName failed its integrity check, so it is being downloaded again." -ForegroundColor Yellow
            Remove-Item -LiteralPath $Destination -Force -ErrorAction Stop
        }
        if (Test-Path -LiteralPath $Destination) {
            Write-HostTimestamp "  Already downloaded - reusing: $FileName"
        }
        else {
            Write-HostTimestamp "  Downloading $FileName ..."
            if (-not (Get-FileDownload -Url $Url -Destination $Destination)) {
                Write-HostTimestamp "  Failed to download $FileName." -ForegroundColor Red
                return $null
            }
            if (-not (Test-UpdatePackageFile -Path $Destination)) {
                Write-HostTimestamp "  The downloaded $FileName failed its integrity check, so it was discarded." -ForegroundColor Red
                Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
                return $null
            }
            Write-HostTimestamp "    Downloaded ($([math]::Round((Get-Item -LiteralPath $Destination).Length / 1MB, 1)) MB)." -ForegroundColor Green
        }

        $Kb = & $GetKb $FileName
        $IsPrimary = ($PrimaryKb -and $FileName -match "(?i)kb$PrimaryKb")
        $Downloaded.Add([PSCustomObject]@{ Path = $Destination; Kb = $Kb; IsPrimary = [bool]$IsPrimary })
    }

    if ($Downloaded.Count -eq 0) {
        Write-HostTimestamp '  No update packages could be downloaded.' -ForegroundColor Red
        return $null
    }

    # Order: non-primary (checkpoints/SSU) first (oldest KB first), then the primary LCU last. If we could
    # not identify the primary KB, fall back to plain KB-ascending order.
    $Ordered = @(
        ($Downloaded | Where-Object { -not $_.IsPrimary } | Sort-Object Kb)
        ($Downloaded | Where-Object { $_.IsPrimary } | Sort-Object Kb)
    )
    if ($Downloaded.Count -gt 1) {
        Write-HostTimestamp "  This update includes $($Downloaded.Count) package(s), which will be integrated in this order:"
        $Ordered | ForEach-Object { Write-HostTimestamp "    - $(Split-Path -Leaf $_.Path)$(if ($_.IsPrimary) { ' (main cumulative update)' })" }
    }

    return @($Ordered | ForEach-Object { $_.Path })
}

#endregion

#region Build stamps
# A stamp is a small JSON record of one finished build: the SHA-256 of the source ISO, the update packages
# that went into it, the build-affecting parameters, and the ISO that came out. A repeat run compares
# itself with the newest stamp and does nothing when all three still match - which is what makes it safe
# to point an hourly scheduled task at a job that takes an hour or two when it does run.

# Hashes in 4 MB reads rather than through Get-FileHash, whose stream is pulled 4 KB at a time. That is
# invisible on a local SSD and brutal on a share or a cloud-synced folder, where every read is a round trip.
function Get-Sha256 {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$ShowProgress
    )
    $BufferSize = 4MB
    $Algorithm = $null
    $Stream = $null
    $Progress = $null
    try {
        $Length = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length
        # On .NET Framework the base factory hands back the managed implementation, so ask for the
        # hardware-accelerated one by name. It does not exist on .NET, where the factory is already
        # accelerated. Resolved with -as rather than try/catch, because the failed New-Object is a
        # terminating error and PowerShell 7 records it in the transcript even though it is caught.
        $Algorithm = if ('System.Security.Cryptography.SHA256Cng' -as [type]) {
            New-Object System.Security.Cryptography.SHA256Cng
        }
        else {
            [System.Security.Cryptography.SHA256]::Create()
        }
        $Stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read, $BufferSize, [System.IO.FileOptions]::SequentialScan)
        $Buffer = New-Object byte[] $BufferSize
        $Done = [long]0
        $NextPercent = 20
        $Timer = [System.Diagnostics.Stopwatch]::StartNew()
        # Reported only for the multi-gigabyte ISOs, where a slow source can make this take minutes. On a
        # console that is a progress line. Without one (a scheduled run), a line every 20% goes to the
        # transcript instead, so its log still shows the hash moving.
        if ($ShowProgress -and $Length -gt 1GB) { $Progress = New-ProgressLine }
        while (($Count = $Stream.Read($Buffer, 0, $Buffer.Length)) -gt 0) {
            [void]$Algorithm.TransformBlock($Buffer, 0, $Count, $null, 0)
            $Done += $Count
            if ($Progress) {
                $Percent = [int][math]::Floor(100 * $Done / $Length)
                if ($Progress.Width -gt 0) {
                    if ($Percent -ne $Progress.Percent) {
                        Update-ProgressLine -State $Progress -Percent $Percent -Detail (Format-ByteProgress -Done $Done -Total $Length -Elapsed $Timer.Elapsed)
                    }
                }
                elseif ($Percent -ge $NextPercent -and $Timer.Elapsed.TotalSeconds -gt 0) {
                    Write-HostTimestamp ('    {0}% ({1:N0} MB/s)' -f $Percent, ($Done / 1MB / $Timer.Elapsed.TotalSeconds))
                    $NextPercent = $Percent + 20
                }
            }
        }
        [void]$Algorithm.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return [System.BitConverter]::ToString($Algorithm.Hash).Replace('-', '')
    }
    catch { return $null }
    finally {
        if ($Progress) { Clear-ProgressLine -State $Progress }
        if ($Stream) { $Stream.Dispose() }
        if ($Algorithm) { $Algorithm.Dispose() }
    }
}

function Get-TextSha256 {
    param([string]$Text)
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (-join ($Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$Text")) | ForEach-Object { $_.ToString('x2') })) }
    finally { $Sha.Dispose() }
}

# Path, size and SHA-256 of every file under a folder, sorted, with the path relative to the folder itself.
# Hashing is the expensive part, so the records are produced once and then used both to decide whether the
# folder changed since the last build and to list what actually went onto the media.
function Get-FolderFileRecords {
    param([Parameter(Mandatory)][string]$Path)
    $Root = (Resolve-Path -LiteralPath $Path).Path.TrimEnd('\')
    $Records = New-Object System.Collections.Generic.List[object]
    $Files = @(Get-ChildItem -LiteralPath $Root -File -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object -Property FullName)
    foreach ($File in $Files) {
        [void]$Records.Add([ordered]@{
                Path   = $File.FullName.Substring($Root.Length)
                SizeKB = [math]::Round($File.Length / 1KB, 2)
                Sha256 = Get-Sha256 -Path $File.FullName
            })
    }
    return $Records.ToArray()
}

# One hash covering every file under a folder, so swapping a driver for a newer one forces a rebuild even
# though the folder path never changed.
function Get-FolderContentHash {
    param([AllowEmptyCollection()][object[]]$Records)
    $Parts = @($Records | ForEach-Object { "$($_.Path.TrimStart('\').ToLowerInvariant())=$($_.Sha256)" })
    return (Get-TextSha256 -Text ($Parts -join '|'))
}

function Format-ShortHash {
    param([string]$Hash)
    if ($Hash -and $Hash.Length -ge 12) { return $Hash.Substring(0, 12) }
    if ($Hash) { return $Hash }
    return '(none)'
}

# Describes the packages that went into a build. Hashing an LCU is not free, so this runs once and both
# the media tattoo and the build stamp use the result.
function Get-UpdateFileRecords {
    param(
        [string[]]$Paths,
        [string]$DownloadDir
    )
    $Records = @()
    foreach ($Path in @($Paths | Sort-Object -Unique)) {
        $Item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
        if (-not $Item) { continue }
        $Records += [ordered]@{
            FileName           = $Item.Name
            Kb                 = if ($Item.Name -match '(?i)kb(\d{6,})') { "KB$($Matches[1])" } else { '' }
            SizeMB             = [math]::Round($Item.Length / 1MB, 1)
            Sha256             = Get-Sha256 -Path $Item.FullName
            # Only packages this script downloaded itself are ever eligible for -AutoClean.
            FromDownloadFolder = ("$($Item.DirectoryName)".TrimEnd('\') -ieq "$DownloadDir".TrimEnd('\'))
        }
    }
    return $Records
}

# The parameters that change what ends up inside the ISO. Folder, logging and scheduling parameters are
# deliberately left out: moving the working folder does not make last month's ISO wrong.
$script:BuildAffectingParameters = @(
    'WindowsVersion', 'Release', 'Language', 'Edition', 'KeepEditions', 'KeepAllEditions',
    'UpdatePath', 'SkipDotNet', 'SkipSetupDU', 'SkipWinRE', 'BaselineOnly', 'IncludePreview', 'ReapplyUpdates', 'SkipUpdates', 'SkipServicing', 'CompressEsd', 'FastCompression', 'VolumeLabel',
    'SkipTattoo', 'StripImageResidue', 'DriverPath', 'AllowUnsignedDrivers', 'ExtraFilesPath'
)

# Flattens those parameters (current values, not just the ones that were passed) into comparable text.
function Get-BuildParameterSet {
    $Set = [ordered]@{}
    foreach ($Name in $script:BuildAffectingParameters) {
        $Value = Get-Variable -Name $Name -ValueOnly -ErrorAction SilentlyContinue
        $Set[$Name] =
            if ($null -eq $Value) { '' }
            elseif ($Value -is [switch]) { [string][bool]$Value.IsPresent }
            elseif ($Value -is [array]) { (@($Value) | ForEach-Object { "$_" }) -join ',' }
            else { "$Value" }
    }
    # The answer file is copied onto the media, so its CONTENT is part of the build - editing it in place
    # has to force a rebuild even though the path never changed.
    $Set['Unattend'] = if ($script:UnattendHash) { $script:UnattendHash } else { '' }
    # Same for the drivers, which are injected into the images rather than copied onto the media.
    $Set['Drivers'] = if ($script:DriverHash) { $script:DriverHash } else { '' }
    $Set['ExtraFiles'] = if ($script:ExtraFilesHash) { $script:ExtraFilesHash } else { '' }
    # Only present when asked for, so turning it on forces one rebuild without changing every older stamp's hash.
    if ($RecoveryIsoPath) { $Set['RecoveryIso'] = 'True' }
    if ($IgnoreOfflineUpdateCap) { $Set['IgnoreOfflineUpdateCap'] = 'True' }
    return $Set
}

function Get-BuildParameterHash {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Set)
    return (Get-TextSha256 -Text ((@($Set.Keys) | ForEach-Object { "$_=$($Set[$_])" }) -join '|'))
}

function Read-BuildStamp {
    if (-not (Test-Path -LiteralPath $StampFile -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $StampFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json) }
    catch {
        Write-HostTimestamp "  The stamp '$StampFile' could not be read ($($_.Exception.Message)), so this is treated as a first run." -ForegroundColor Yellow
        return $null
    }
}

# The stamp is wanted twice, once to guess Server versus client before an ISO exists and again by the
# rebuild check, and reading it twice would report an unreadable stamp twice.
function Get-PreviousBuildStamp {
    if (-not $script:PreviousStampRead) {
        $script:PreviousStamp = Read-BuildStamp
        $script:PreviousStampRead = $true
    }
    return $script:PreviousStamp
}

# Every stamp still on disk, newest first. -AutoClean uses this to know which downloads and ISOs are ones
# this script produced, so it never touches anything else in those folders.
function Get-BuildStampHistory {
    $Stamps = New-Object System.Collections.Generic.List[object]
    foreach ($File in @(Get-ChildItem -LiteralPath $StampHistoryDir -Filter 'stamp_*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        try { $Stamps.Add((Get-Content -LiteralPath $File.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json)) } catch { }
    }
    return $Stamps.ToArray()
}

# Windows PowerShell 5.1 indents nested JSON to the column of its opening brace, so the deeper parts of
# a stamp end up far off to the right. Re-indent the compressed form to a fixed two spaces instead.
function Format-Json {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Json,
        [int]$IndentWidth = 2
    )
    $Builder = New-Object System.Text.StringBuilder
    $Newline = [Environment]::NewLine
    $Depth = 0
    $InString = $false
    for ($i = 0; $i -lt $Json.Length; $i++) {
        $Char = $Json[$i]
        if ($InString) {
            # A backslash escapes whatever follows, so consume that before looking for the closing quote.
            if ($Char -eq '\' -and $i + 1 -lt $Json.Length) {
                # 5.1 writes < > & and ' as \u00XX, which is valid JSON but unreadable in a file meant for people.
                $Hex = if ($Json[$i + 1] -eq 'u' -and $i + 5 -lt $Json.Length) { $Json.Substring($i + 2, 4) } else { '' }
                if ($Hex -in '003c', '003e', '0026', '0027') {
                    [void]$Builder.Append([char][Convert]::ToInt32($Hex, 16))
                    $i += 5
                    continue
                }
                [void]$Builder.Append($Char)
                [void]$Builder.Append($Json[++$i])
                continue
            }
            [void]$Builder.Append($Char)
            if ($Char -eq '"') { $InString = $false }
            continue
        }
        if ($Char -eq '"') { $InString = $true; [void]$Builder.Append($Char); continue }
        if ($Char -eq ':') { [void]$Builder.Append(': '); continue }
        if ($Char -eq ',') { [void]$Builder.Append(",$Newline" + (' ' * ($Depth * $IndentWidth))); continue }
        if ($Char -eq '{' -or $Char -eq '[') {
            [void]$Builder.Append($Char)
            $Close = if ($Char -eq '{') { '}' } else { ']' }
            # An empty object or array stays on one line rather than spending three lines on nothing.
            if ($i + 1 -lt $Json.Length -and $Json[$i + 1] -eq $Close) { [void]$Builder.Append($Close); $i++; continue }
            $Depth++
            [void]$Builder.Append($Newline + (' ' * ($Depth * $IndentWidth)))
            continue
        }
        if ($Char -eq '}' -or $Char -eq ']') {
            $Depth--
            [void]$Builder.Append($Newline + (' ' * ($Depth * $IndentWidth)) + $Char)
            continue
        }
        [void]$Builder.Append($Char)
    }
    return $Builder.ToString()
}

function Write-BuildStamp {
    param([Parameter(Mandatory)]$Stamp)
    try {
        foreach ($Dir in @($StampRoot, $StampHistoryDir)) {
            if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force -ErrorAction Stop | Out-Null }
        }
        $Json = Format-Json -Json ($Stamp | ConvertTo-Json -Depth 8 -Compress)
        Set-Content -LiteralPath $StampFile -Value $Json -Encoding UTF8 -ErrorAction Stop
        $HistoryFile = Join-Path -Path $StampHistoryDir -ChildPath ("stamp_{0}.json" -f (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
        Set-Content -LiteralPath $HistoryFile -Value $Json -Encoding UTF8 -ErrorAction Stop
        Write-HostTimestamp "  Stamp written: $StampFile" -ForegroundColor Green
        Write-HostTimestamp "  History copy : $HistoryFile"
        Get-ChildItem -LiteralPath $StampHistoryDir -Filter 'stamp_*.json' -File -ErrorAction SilentlyContinue |
            Sort-Object -Property LastWriteTime -Descending |
            Select-Object -Skip $StampHistoryCount |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    catch {
        Write-HostTimestamp "  Could not write the build stamp: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# Hashes already taken for a file, keyed on its path, size and write time. Reading 8 GB costs minutes on
# slow storage, and a run that dies during servicing would otherwise make the next one pay it all over
# again, because the build stamp is only written once a build has finished.
function Read-HashCache {
    if (-not (Test-Path -LiteralPath $HashCacheFile -PathType Leaf)) { return @() }
    try {
        # Windows PowerShell 5.1 emits a deserialised array as ONE pipeline item, so it has to be assigned
        # before @() can enumerate it. Wrapping the call itself yields an array holding a single array.
        $Parsed = Get-Content -LiteralPath $HashCacheFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        return @($Parsed)
    }
    catch { return @() }   # an unreadable cache costs a re-hash, so it is rebuilt rather than reported
}

# True when a write time read back from a stamp or the hash cache is the file's current one. Windows PowerShell
# hands the recorded value back as the round-trip string it was saved as, but PowerShell 7's ConvertFrom-Json
# turns it into a DateTime, whose text form drops the fraction of a second, so comparing text never matches there.
function Test-SameWriteTime {
    param(
        $Recorded,
        [Parameter(Mandatory)][datetime]$Actual
    )
    if (-not $Recorded) { return $false }
    if ($Recorded -isnot [datetime]) {
        $Parsed = [datetime]::MinValue
        if (-not [datetime]::TryParse("$Recorded", [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$Parsed)) { return $false }
        $Recorded = $Parsed
    }
    return ($Recorded.ToUniversalTime().Ticks -eq $Actual.ToUniversalTime().Ticks)
}

function Get-CachedSha256 {
    param([Parameter(Mandatory)][System.IO.FileInfo]$Item)
    foreach ($Entry in @(Read-HashCache)) {
        if ("$($Entry.Path)" -ieq $Item.FullName -and
            "$($Entry.Length)" -eq "$($Item.Length)" -and
            (Test-SameWriteTime -Recorded $Entry.LastWriteTimeUtc -Actual $Item.LastWriteTimeUtc)) {
            return "$($Entry.Sha256)"
        }
    }
    return $null
}

function Set-CachedSha256 {
    param(
        [Parameter(Mandatory)][System.IO.FileInfo]$Item,
        [Parameter(Mandatory)][string]$Sha256
    )
    try {
        $Entries = New-Object System.Collections.Generic.List[object]
        [void]$Entries.Add([ordered]@{
                Path             = $Item.FullName
                Length           = $Item.Length
                LastWriteTimeUtc = $Item.LastWriteTimeUtc.ToString('o')
                Sha256           = $Sha256
                HashedUtc        = (Get-Date).ToUniversalTime().ToString('o')
            })
        foreach ($Entry in @(Read-HashCache)) {
            # Dropping older rows for this path keeps one per file, whatever it hashed to before.
            if ("$($Entry.Path)" -ine $Item.FullName) { [void]$Entries.Add($Entry) }
        }
        if (-not (Test-Path -LiteralPath $StampRoot)) { New-Item -ItemType Directory -Path $StampRoot -Force -ErrorAction Stop | Out-Null }
        $Kept = @($Entries | Select-Object -First 20)
        Set-Content -LiteralPath $HashCacheFile -Value (Format-Json -Json ($Kept | ConvertTo-Json -Depth 4 -Compress)) -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        Write-HostTimestamp "  Could not record the hash for a later run: $($_.Exception.Message)"
    }
}

# SHA-256 of the source ISO, reused from the stamp when this is provably the same file that was hashed
# last time (same path, size and write time). Re-reading 8 GB on every hourly run buys nothing.
function Get-SourceIsoHash {
    param(
        [Parameter(Mandatory)][string]$Path,
        $Stamp
    )
    $Item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $Item) { return $null }
    if ($Stamp -and $Stamp.Source -and $Stamp.Source.Sha256 -and
        "$($Stamp.Source.Path)" -ieq $Item.FullName -and
        "$($Stamp.Source.Length)" -eq "$($Item.Length)" -and
        (Test-SameWriteTime -Recorded $Stamp.Source.LastWriteTimeUtc -Actual $Item.LastWriteTimeUtc)) {
        Write-HostTimestamp '  The source ISO is untouched since the last run, so its recorded hash is reused.'
        return "$($Stamp.Source.Sha256)"
    }
    $Cached = Get-CachedSha256 -Item $Item
    if ($Cached) {
        Write-HostTimestamp '  The source ISO was hashed by an earlier run that did not finish, and it has not changed since, so that hash is reused.'
        return $Cached
    }
    Write-HostTimestamp "  Hashing the source ISO ($([math]::Round($Item.Length / 1GB, 2)) GB)..."
    $Hash = Get-Sha256 -Path $Path -ShowProgress
    # Saved before the caller does anything else with it, which is the whole point of the cache.
    if ($Hash) { Set-CachedSha256 -Item $Item -Sha256 $Hash }
    return $Hash
}

# Resolves the newest catalog entry for a query WITHOUT downloading it - the cheap half of
# Get-LatestCatalogPackage, so a scheduled run can see what Microsoft is offering for the price of one
# web request. Returns $null when the catalog cannot be reached or nothing matches.
function Get-CatalogLatestEntry {
    param(
        [Parameter(Mandatory)][string]$Query,
        [string]$TitleInclude,
        [string]$TitleExclude,
        [switch]$AllowPreview,
        [switch]$BaselineOnly,
        [datetime]$NotAfter,     # optional upper bound - packages released after this date are excluded
        [ValidateSet('SafeOS', 'Setup')][string]$DynamicUpdateKind  # keep only this kind of Dynamic Update
    )
    $Results = Search-UpdateCatalogUpTo -Query $Query -NotAfter $(if ($PSBoundParameters.ContainsKey('NotAfter')) { $NotAfter })
    if (-not $Results -or $Results.Count -eq 0) { return $null }
    $Filtered = $Results
    if ($TitleInclude) { $Filtered = $Filtered | Where-Object { $_.Title -match $TitleInclude } }
    if ($TitleExclude) { $Filtered = $Filtered | Where-Object { $_.Title -notmatch $TitleExclude } }
    if (-not $AllowPreview) { $Filtered = $Filtered | Where-Object { $_.Title -notmatch '(?i)preview' } }
    if ($PSBoundParameters.ContainsKey('NotAfter')) {
        $Filtered = $Filtered | Where-Object { $_.LastUpdated -and ([datetime]$_.LastUpdated) -le $NotAfter }
    }
    if ($DynamicUpdateKind -and $Filtered) { $Filtered = Select-DynamicUpdateEntry -Candidates @($Filtered) -Kind $DynamicUpdateKind }
    if ($BaselineOnly -and $Filtered) { $Filtered = Select-HotpatchBaselineEntry -Query $Query -Candidates @($Filtered) -TitleInclude $TitleInclude -TitleExclude $TitleExclude }
    if (-not $Filtered) { return $null }
    return ($Filtered |
        Sort-Object -Property @{ Expression = { $_.LastUpdated }; Descending = $true }, @{ Expression = { $_.SizeMB }; Descending = $true } |
        Select-Object -First 1)
}

# Identifies a catalog entry for comparison: the KB number plus the date Microsoft last touched it, since
# the same KB does get re-released and a re-release is a different package.
function Get-CatalogEntryTag {
    param($Entry)
    if (-not $Entry) { return 'none' }
    $Kb = if ($Entry.Title -match '(?i)KB(\d{6,})') { $Matches[1] } else { $Entry.Guid }
    $Date = if ($Entry.LastUpdated) { ([datetime]$Entry.LastUpdated).ToString('yyyy-MM-dd') } else { '' }
    return "KB$Kb@$Date"
}

# The updates a build with the current parameters would integrate right now, as "Role=KB@date" strings.
# Comparing this list with the one in the last stamp is what tells a scheduled run whether anything new
# has been published. Returns $null when the catalog could not be reached at all, so the caller can tell
# "nothing new" apart from "could not find out".
function Get-ExpectedUpdateSet {
    param(
        [string]$FeatureName,
        [string]$CatalogArch,
        [int]$Build              # the image's OS build, for the same offline cap the download step applies
    )

    if ($SkipUpdates) { return @('None') }
    if ($UpdatePath) {
        # Locally supplied packages: their names and sizes are the identity, no catalog involved.
        $Files = @(Get-ChildItem -Path $UpdatePath -Include '*.msu', '*.cab' -File -Recurse -ErrorAction SilentlyContinue)
        return @($Files | ForEach-Object { "Local=$($_.Name):$($_.Length)" } | Sort-Object)
    }
    if (-not $CatalogArch) { return $null }
    # The server product name carries no branding of its own, so without a feature update it matches every
    # Server release in the catalog and no query can identify this media.
    if ($script:EffectiveServer -and -not $FeatureName) { return $null }

    $Product = Get-CatalogProductQuery -FeatureUpdate $FeatureName
    $Include = '(?i)cumulative update (preview )?for (windows|microsoft server operating system)'
    $Exclude = Get-LcuTitleExclude
    $Set = New-Object System.Collections.Generic.List[string]
    $script:CatalogTitles = @{}

    # Same queries (including the broader fallback) and offline cap the download step uses, so the two always agree.
    $Cap = @{}
    $Cutoff = Get-OfflineLcuCutoff -Build $Build
    if ($Cutoff) {
        $Cap.NotAfter = $Cutoff
    }
    # Outside the if, so a cap turned off with -IgnoreOfflineUpdateCap still warns and is recorded.
    Write-OfflineLcuCapNote -Build $Build
    $Lcu = Get-CatalogLatestEntry -Query "Cumulative Update for $Product for $CatalogArch-based Systems" -TitleInclude $Include -TitleExclude $Exclude -AllowPreview:$IncludePreview -BaselineOnly:$BaselineOnly @Cap
    if (-not $Lcu -and -not $script:EffectiveServer) {
        $Lcu = Get-CatalogLatestEntry -Query "Cumulative Update for $(Get-CatalogProductQuery) for $CatalogArch-based Systems" -TitleInclude $Include -TitleExclude $Exclude -AllowPreview:$IncludePreview -BaselineOnly:$BaselineOnly @Cap
    }
    if (-not $Lcu) { return $null }
    $script:CatalogTitles['LCU'] = $Lcu.Title
    $Set.Add("LCU=$(Get-CatalogEntryTag -Entry $Lcu)")

    if (-not $SkipDotNet) {
        $DotNet = Get-CatalogLatestEntry -Query "Cumulative Update for .NET Framework $Product for $CatalogArch" -TitleInclude '(?i)\.net framework' -TitleExclude '(?i)dynamic update' -AllowPreview:$IncludePreview
        $Set.Add("DotNet=$(Get-CatalogEntryTag -Entry $DotNet)")
        if ($DotNet) { $script:CatalogTitles['DotNet'] = $DotNet.Title }
    }
    if (-not $SkipSetupDU) {
        # Bounds the Setup Dynamic Update by the LCU's own date so a stamp comparison always agrees with
        # what the download step would actually pick (see Get-LatestCatalogPackage's -NotAfter).
        $SetupDuArgs = Get-DynamicUpdateSearch -Product $Product -CatalogArch $CatalogArch
        $SetupDuArgs.DynamicUpdateKind = 'Setup'
        $SetupDuArgs.AllowPreview = $IncludePreview
        if ($Lcu.LastUpdated) { $SetupDuArgs.NotAfter = $Lcu.LastUpdated }
        $SetupDu = Get-CatalogLatestEntry @SetupDuArgs
        $Set.Add("SetupDU=$(Get-CatalogEntryTag -Entry $SetupDu)")
        if ($SetupDu) { $script:CatalogTitles['SetupDU'] = $SetupDu.Title }
    }
    if (-not $SkipWinRE) {
        # The same search and kind check the download step uses, bounded by the LCU's date for the same
        # reason the Setup DU is, so a stamp comparison agrees with what the download step would pick.
        $SafeOsArgs = Get-DynamicUpdateSearch -Product $Product -CatalogArch $CatalogArch
        $SafeOsArgs.DynamicUpdateKind = 'SafeOS'
        $SafeOsArgs.AllowPreview = $IncludePreview
        if ($Lcu.LastUpdated) { $SafeOsArgs.NotAfter = $Lcu.LastUpdated }
        $SafeOs = Get-CatalogLatestEntry @SafeOsArgs
        $Set.Add("SafeOS=$(Get-CatalogEntryTag -Entry $SafeOs)")
        if ($SafeOs) { $script:CatalogTitles['SafeOS'] = $SafeOs.Title }
    }
    return @($Set)
}

# Decides whether this run has anything to do. Returns the decision plus the reasons behind it, so the
# log always says why an hour of work is - or is not - about to start.
function Test-RebuildNeeded {
    param(
        $Stamp,
        [string]$SourceHash,
        [System.Collections.IDictionary]$ParameterSet,
        [string[]]$ExpectedUpdates,
        # The last build's ISO being gone is then reported but is no reason to rebuild (-IgnoreMissingIso).
        [switch]$IgnoreMissingIso
    )

    $Reasons = New-Object System.Collections.Generic.List[string]
    # Reported with the reasons, but not reasons to rebuild on their own.
    $Notes = New-Object System.Collections.Generic.List[string]

    if (-not $Stamp) {
        $Reasons.Add('no previous stamp was found, so this is treated as a first build')
        return [pscustomobject]@{ Rebuild = $true; Reasons = @($Reasons) }
    }

    if ("$($Stamp.Source.Sha256)" -ne "$SourceHash") {
        $Reasons.Add("the source ISO changed (stamp: $(Format-ShortHash "$($Stamp.Source.Sha256)"), now: $(Format-ShortHash $SourceHash))")
    }

    if ("$($Stamp.ParametersHash)" -ne (Get-BuildParameterHash -Set $ParameterSet)) {
        $Changed = @()
        foreach ($Key in @($ParameterSet.Keys)) {
            $Old = if ($Stamp.Parameters -and ($Stamp.Parameters.PSObject.Properties.Name -contains $Key)) { "$($Stamp.Parameters.$Key)" } else { '(not recorded)' }
            if ($Old -ne "$($ParameterSet[$Key])") { $Changed += "$Key '$Old' -> '$($ParameterSet[$Key])'" }
        }
        $Reasons.Add("the build parameters changed$(if ($Changed) { ": $($Changed -join ', ')" })")
    }

    $Recorded = @()
    if ($Stamp.Updates -and $Stamp.Updates.Catalog) { $Recorded = @($Stamp.Updates.Catalog | ForEach-Object { "$_" } | Sort-Object) }
    if ($null -eq $ExpectedUpdates) {
        # A network blip must not trigger a two-hour rebuild, so the next scheduled run will look again.
        $Notes.Add('the Microsoft Update Catalog could not be reached, so this run assumes nothing new has been published')
    }
    elseif ($Recorded.Count -eq 0) {
        $Reasons.Add('the last stamp did not record which updates were used')
    }
    else {
        $Now = @($ExpectedUpdates | ForEach-Object { "$_" } | Sort-Object)
        if (($Recorded -join '|') -ne ($Now -join '|')) {
            $Reasons.Add("the available updates changed (stamp: $($Recorded -join ', ') / now: $($Now -join ', '))")
        }
    }

    if (-not $Stamp.Output -or -not $Stamp.Output.Path) {
        $Reasons.Add('the last stamp does not name an output ISO')
    }
    elseif (-not (Test-Path -LiteralPath "$($Stamp.Output.Path)" -PathType Leaf)) {
        if ($IgnoreMissingIso) { $Notes.Add("the ISO from the last build is gone ($($Stamp.Output.Path)), which -IgnoreMissingIso does not count as a reason to rebuild") }
        else { $Reasons.Add("the ISO from the last build is gone ($($Stamp.Output.Path))") }
    }

    return [pscustomobject]@{ Rebuild = ($Reasons.Count -gt 0); Reasons = @($Reasons) + @($Notes) }
}

#endregion

#region Housekeeping (-AutoClean)
# Only files this script recorded in a stamp are ever deleted, so anything else living in the same folders
# (a hand-placed ISO, someone else's .msu) is left completely alone.
function Invoke-AutoClean {
    param(
        $CurrentStamp,
        [object[]]$History,
        [int]$KeepIsoCount,
        [string[]]$Protected
    )

    $ProtectedPaths = @(@($Protected) | Where-Object { $_ } | ForEach-Object { "$_".TrimEnd('\').ToLowerInvariant() })

    # 1. Update packages: everything a stamp says was downloaded into the download folder, except the ones
    #    the newest build still uses.
    $Keep = @()
    if ($CurrentStamp -and $CurrentStamp.Updates -and $CurrentStamp.Updates.Files) {
        $Keep = @($CurrentStamp.Updates.Files | ForEach-Object { "$($_.FileName)" })
    }
    $Known = New-Object System.Collections.Generic.List[string]
    foreach ($Stamp in @($History)) {
        if (-not $Stamp -or -not $Stamp.Updates -or -not $Stamp.Updates.Files) { continue }
        foreach ($Entry in @($Stamp.Updates.Files)) {
            # Packages the user pointed at with -UpdatePath are not ours to delete.
            if ($Entry.FileName -and $Entry.FromDownloadFolder) { $Known.Add("$($Entry.FileName)") }
        }
    }

    $RemovedUpdates = 0
    $FreedMB = 0
    foreach ($Name in @($Known | Sort-Object -Unique)) {
        if ($Keep -contains $Name) { continue }
        # A stamp is written by this script, but it is still a file on disk: never let a name out of one
        # escape the download folder.
        if ($Name -match '[\\/:]' -or $Name -notmatch '(?i)\.(msu|cab)$') { continue }
        $Path = Join-Path -Path $DlDir -ChildPath $Name
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { continue }
        if ($ProtectedPaths -contains $Path.ToLowerInvariant()) { continue }
        try {
            $SizeMB = (Get-Item -LiteralPath $Path).Length / 1MB
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
            $RemovedUpdates++
            $FreedMB += $SizeMB
            Write-HostTimestamp ('  Deleted superseded update: {0} ({1:N0} MB)' -f $Name, $SizeMB)
        }
        catch { Write-HostTimestamp "  Could not delete '$Name': $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    if ($RemovedUpdates -eq 0) { Write-HostTimestamp '  No superseded update packages to remove.' }

    # 2. Generated ISOs: keep the newest -KeepIsoCount, delete the rest. Candidates are the ISOs named in
    #    the stamps plus any still sitting in the output folder under this script's generated name pattern
    #    (their stamp may have aged out of the history).
    $Candidates = @{}
    foreach ($Stamp in (@($CurrentStamp) + @($History))) {
        if (-not $Stamp -or -not $Stamp.Output -or -not $Stamp.Output.Path) { continue }
        $Item = Get-Item -LiteralPath "$($Stamp.Output.Path)" -ErrorAction SilentlyContinue
        if ($Item -and -not $Item.PSIsContainer) { $Candidates[$Item.FullName.ToLowerInvariant()] = $Item }
    }
    # Must track every tag Get-DefaultIsoName can emit, including the Server release names and the
    # optional locale tag between architecture and build. The old Server* tags stay listed so ISOs from
    # before the rename are still recognised as this script's own work.
    $GeneratedName = '(Win10|Win11|Windows|WinSrv[A-Za-z0-9]*|Server[A-Za-z0-9]*)_[A-Za-z0-9]+_[A-Za-z0-9]+(_[A-Za-z0-9]+)?(_[\d.]+)?_\d{8}-\d{4}.*\.iso$'
    # When the output is a remote file path, $FinishedIsoDir is still the default local folder and any ISOs
    # there are orphans from earlier runs, not candidates for this remote-output run.
    if (-not $OutputIsRemote) {
        foreach ($Item in @(Get-ChildItem -LiteralPath $FinishedIsoDir -Filter '*.iso' -File -ErrorAction SilentlyContinue)) {
            # A -RecoveryIsoPath ISO follows the same naming but must not use up a -KeepIsoCount slot.
            if ($Item.Name -match $GeneratedName -and $Item.Name -notmatch '_Recovery_') { $Candidates[$Item.FullName.ToLowerInvariant()] = $Item }
        }
    }

    if ($Candidates.Count -gt 0) {
        Write-HostTimestamp "AutoClean candidates ($($Candidates.Count)):"
        foreach ($Candidate in $Candidates.Values) {
            Write-HostTimestamp "  $($Candidate.FullName)"
        }
    }

    $Ordered = @($Candidates.Values | Sort-Object -Property LastWriteTime -Descending)
    $Stale = @($Ordered | Select-Object -Skip $KeepIsoCount | Where-Object { $ProtectedPaths -notcontains $_.FullName.ToLowerInvariant() })
    if ($Ordered.Count -gt 0) {
        Write-HostTimestamp "  Found $($Ordered.Count) generated ISO(s), keeping the newest $KeepIsoCount."
    }
    $RemovedIsos = 0
    foreach ($Item in $Stale) {
        try {
            $SizeMB = $Item.Length / 1MB
            Remove-Item -LiteralPath $Item.FullName -Force -ErrorAction Stop
            $RemovedIsos++
            $FreedMB += $SizeMB
            Write-HostTimestamp ('  Deleted old ISO: {0} ({1:N0} MB)' -f $Item.Name, $SizeMB)
        }
        catch { Write-HostTimestamp "  Could not delete '$($Item.FullName)': $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    if ($RemovedIsos -eq 0) { Write-HostTimestamp '  No old ISOs to remove.' }

    # 3. Locally cached source ISOs: a copy this script made of a remote/cloud -IsoPath under $DlDir, using
    #    the source's own file name. A stamp only records a RemoteOrigin when that happened, so an ISO the
    #    user dropped into $DlDir themselves, or one this script downloaded directly, is never a candidate.
    $KeepSourceIso = @()
    if ($CurrentStamp -and $CurrentStamp.Source -and "$($CurrentStamp.Source.RemoteOrigin)") {
        $KeepSourceIso = @("$($CurrentStamp.Source.FileName)")
    }
    $KnownSourceIso = @{}
    foreach ($Stamp in @($History)) {
        if (-not $Stamp -or -not $Stamp.Source -or -not "$($Stamp.Source.RemoteOrigin)") { continue }
        $FileName = "$($Stamp.Source.FileName)"
        # History is newest first, so the first record seen for a name is the one whose size is trusted.
        if ($FileName -and -not $KnownSourceIso.ContainsKey($FileName)) { $KnownSourceIso[$FileName] = [int64]$Stamp.Source.Length }
    }

    $RemovedSourceIsos = 0
    foreach ($FileName in @($KnownSourceIso.Keys | Sort-Object)) {
        if ($KeepSourceIso -contains $FileName) { continue }
        # A stamp is written by this script, but it is still a file on disk: never let a name out of one
        # escape the download folder.
        if ($FileName -match '[\\/:]' -or $FileName -notmatch '(?i)\.iso$') { continue }
        $Path = Join-Path -Path $DlDir -ChildPath $FileName
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { continue }
        if ($ProtectedPaths -contains $Path.ToLowerInvariant()) { continue }
        $OnDisk = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
        # A same-named file whose size no longer matches what was stamped is not the file this script
        # cached, so it is left alone rather than risk deleting something the user swapped in by hand.
        if (-not $OnDisk -or ($KnownSourceIso[$FileName] -gt 0 -and $OnDisk.Length -ne $KnownSourceIso[$FileName])) { continue }
        try {
            $SizeMB = $OnDisk.Length / 1MB
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
            $RemovedSourceIsos++
            $FreedMB += $SizeMB
            Write-HostTimestamp ('  Deleted stale cached source ISO: {0} ({1:N0} MB)' -f $FileName, $SizeMB)
        }
        catch { Write-HostTimestamp "  Could not delete '$FileName': $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    if ($RemovedSourceIsos -eq 0) { Write-HostTimestamp '  No stale cached source ISOs to remove.' }

    # 4. Recovery ISOs, counted on their own so they never take an installation ISO's -KeepIsoCount slot.
    $RemovedRecoveryIsos = 0
    if ($RecoveryIsoDir) {
        $RecoveryCleanup = Remove-StaleRecoveryIso -Directory $RecoveryIsoDir -KeepCount $KeepIsoCount -Protected $ProtectedPaths
        $RemovedRecoveryIsos = $RecoveryCleanup.Removed
        $FreedMB += $RecoveryCleanup.FreedMB
    }

    Write-HostTimestamp ('  Cleanup removed {0} update package(s), {1} ISO(s), {2} recovery ISO(s) and {3} cached source ISO(s), freeing {4:N1} GB.' -f $RemovedUpdates, $RemovedIsos, $RemovedRecoveryIsos, $RemovedSourceIsos, ($FreedMB / 1024)) -ForegroundColor Green
}

#endregion

#region Scheduled task registration
# Rebuilds this run's command line for the task, dropping the parameters that only make sense when a human
# typed them and adding -Scheduled so the task never waits at a prompt.
function Get-ScheduledTaskArgumentString {
    $Excluded = @(
        'RegisterScheduledTask', 'UnregisterScheduledTask', 'Schedule', 'ScheduleTime', 'ScheduleDay',
        'TaskName', 'TaskUsername', 'TaskPassword', 'PromptTaskPassword', 'CheckOnly', 'Force', 'ListEditions', 'Unattended', 'SkipInteractive', 'Scheduled',
        'ServiceWinRE', 'Server'
    )
    # -Command keeps single-quoted string literals intact; -File strips quotes and misreads
    # hyphen-prefixed values (e.g. '-unattended') as switch names.
    $EscapedPath = $script:ScriptPath -replace "'", "''"
    $Parts = New-Object System.Collections.Generic.List[string]
    $Parts.Add("& '$EscapedPath'")
    $Parts.Add('-Scheduled')

    foreach ($Name in @($script:ScriptBoundParameters.Keys)) {
        if ($Excluded -contains $Name) { continue }
        $Value = $script:ScriptBoundParameters[$Name]
        if ($Value -is [switch]) {
            if ($Value.IsPresent) { $Parts.Add("-$Name") }
            continue
        }
        $Parts.Add("-$Name")
        foreach ($Item in @($Value)) {
            $EscapedItem = "$Item" -replace "'", "''"
            $Parts.Add("'$EscapedItem'")
        }
    }
    return "-NoProfile -ExecutionPolicy Bypass -Command `"$($Parts -join ' ')`""
}

# Microsoft publishes Patch Tuesday updates around 10:00 Pacific, so -Schedule PatchTuesday aims for 10:30
# Pacific translated into this machine's time zone. Pacific and local DST rules drift apart during the
# year, so the latest local equivalent across the next twelve Patch Tuesdays is used: running late is
# harmless (the stamp check exits in a minute or two), running early misses that month's updates for a
# whole month. Returns $null when the Pacific zone cannot be resolved.
function Get-PatchTuesdayStart {
    $Pacific = $null
    foreach ($Id in @('Pacific Standard Time', 'America/Los_Angeles')) {
        try { $Pacific = [System.TimeZoneInfo]::FindSystemTimeZoneById($Id); break } catch { }
    }
    if (-not $Pacific) { return $null }

    $LatestSameDay = [timespan]::Zero
    $LatestNextDay = $null
    $FirstOfThisMonth = Get-Date -Day 1 -Hour 0 -Minute 0 -Second 0 -Millisecond 0
    for ($Index = 0; $Index -lt 12; $Index++) {
        $FirstOfMonth = $FirstOfThisMonth.AddMonths($Index)
        $ToTuesday = ([int][System.DayOfWeek]::Tuesday - [int]$FirstOfMonth.DayOfWeek + 7) % 7
        $SecondTuesday = $FirstOfMonth.AddDays($ToTuesday + 7)
        $PacificStart = [datetime]::new($SecondTuesday.Year, $SecondTuesday.Month, $SecondTuesday.Day, 10, 30, 0, [System.DateTimeKind]::Unspecified)
        $LocalStart = [System.TimeZoneInfo]::ConvertTime($PacificStart, $Pacific, [System.TimeZoneInfo]::Local)
        if ($LocalStart.Date -ne $SecondTuesday.Date) {
            if ($null -eq $LatestNextDay -or $LocalStart.TimeOfDay -gt $LatestNextDay) { $LatestNextDay = $LocalStart.TimeOfDay }
        }
        elseif ($LocalStart.TimeOfDay -gt $LatestSameDay) {
            $LatestSameDay = $LocalStart.TimeOfDay
        }
    }

    # Where any month spills over midnight the whole schedule moves to the following local day, and only
    # those months set the time - any month that did land on the Tuesday is then at most a few hours late.
    $CrossesMidnight = ($null -ne $LatestNextDay)
    $StartTime = if ($CrossesMidnight) { $LatestNextDay } else { $LatestSameDay }
    $ZoneName = if ($Pacific.IsDaylightSavingTime((Get-Date))) { $Pacific.DaylightName } else { $Pacific.StandardName }

    return [pscustomobject]@{
        TimeOfDay       = $StartTime
        CrossesMidnight = $CrossesMidnight
        ZoneName        = $ZoneName
    }
}

function Register-UpdaterScheduledTask {
    if (-not (Get-Command -Name Register-ScheduledTask -ErrorAction SilentlyContinue)) {
        throw 'The ScheduledTasks PowerShell module is not available on this machine.'
    }
    if (-not $script:ScriptPath -or -not (Test-Path -LiteralPath $script:ScriptPath)) {
        throw 'The path of this script could not be determined, so a scheduled task cannot point at it.'
    }

    if ($TaskPassword -and -not $TaskUsername) {
        throw '-TaskPassword requires -TaskUsername. Omit both to run the task as SYSTEM.'
    }

    # NT SERVICE\ virtual accounts are synthetic and will not resolve through NTAccount.Translate
    if ($TaskUsername -and $TaskUsername -notlike 'NT SERVICE\*') {
        try {
            ([System.Security.Principal.NTAccount]$TaskUsername).Translate(
                [System.Security.Principal.SecurityIdentifier]) | Out-Null
        }
        catch {
            throw "The account '$TaskUsername' could not be resolved: $($_.Exception.Message)"
        }
    }

    $TimeText = $ScheduleTime
    $PatchTuesday = $null
    if ($Schedule -eq 'PatchTuesday') {
        $PatchTuesday = Get-PatchTuesdayStart
        if (-not $script:ScriptBoundParameters.ContainsKey('ScheduleTime')) {
            $TimeText = if ($PatchTuesday) { ([datetime]::Today.Add($PatchTuesday.TimeOfDay)).ToString('HH:mm') } else { '10:30' }
        }
    }

    if ($TimeText -notmatch '^(\d{1,2}):(\d{2})$') {
        throw "-ScheduleTime '$TimeText' is not a valid 24-hour HH:mm time."
    }
    $Hour = [int]$Matches[1]
    $Minute = [int]$Matches[2]
    if ($Hour -gt 23 -or $Minute -gt 59) {
        throw "-ScheduleTime '$TimeText' is not a valid 24-hour HH:mm time."
    }
    # Anchor the trigger on today's date at that time.
    $Start = Get-Date -Hour $Hour -Minute $Minute -Second 0 -Millisecond 0

    # Register-ScheduledTask rejects the MSFT_Task*Monthly*Trigger CIM classes outright ("the parameter is
    # incorrect"), so a monthly schedule is registered with a placeholder weekly trigger and then rewritten
    # through the task's own XML, where Task Scheduler does accept a monthly calendar trigger.
    $CalendarXml = $null
    $MonthsXml = '<Months><January /><February /><March /><April /><May /><June /><July /><August /><September /><October /><November /><December /></Months>'

    switch ($Schedule) {
        'Hourly' {
            # No repetition duration = repeat indefinitely.
            $Trigger = New-ScheduledTaskTrigger -Once -At $Start -RepetitionInterval (New-TimeSpan -Hours 1)
            $When = "every hour, starting at $($Start.ToString('HH:mm'))"
        }
        'Daily' {
            $Trigger = New-ScheduledTaskTrigger -Daily -At $Start
            $When = "every day at $($Start.ToString('HH:mm'))"
        }
        'Weekly' {
            $DayName = if ($ScheduleDay) { $ScheduleDay } else { 'Sunday' }
            $Day = $null
            try { $Day = [System.DayOfWeek][enum]::Parse([System.DayOfWeek], $DayName, $true) }
            catch { throw "-ScheduleDay '$DayName' is not a weekday name (use e.g. Sunday, Monday...)." }
            $Trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At $Start
            $When = "every $Day at $($Start.ToString('HH:mm'))"
        }
        'Monthly' {
            $DayNumber = if ($ScheduleDay) { $ScheduleDay } else { '15' }
            if ($DayNumber -notmatch '^\d{1,2}$' -or [int]$DayNumber -lt 1 -or [int]$DayNumber -gt 31) {
                throw "-ScheduleDay '$DayNumber' is not a day of the month (use 1-31) for a monthly schedule."
            }
            $Trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $Start
            $CalendarXml = "<ScheduleByMonth><DaysOfMonth><Day>$([int]$DayNumber)</Day></DaysOfMonth>$MonthsXml</ScheduleByMonth>"
            $When = "on day $DayNumber of every month at $($Start.ToString('HH:mm'))"
        }
        'PatchTuesday' {
            if ($ScheduleDay) {
                Write-HostTimestamp "-ScheduleDay '$ScheduleDay' is ignored by -Schedule PatchTuesday." -ForegroundColor Yellow
            }
            $PacificNote = ''
            if ($PatchTuesday -and -not $script:ScriptBoundParameters.ContainsKey('ScheduleTime') -and $PatchTuesday.TimeOfDay -ne [timespan]::new(10, 30, 0)) {
                $PacificNote = " (10:30 $($PatchTuesday.ZoneName) in local time)"
            }
            $Trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $Start
            if ($PatchTuesday -and $PatchTuesday.CrossesMidnight) {
                # 10:30 Pacific lands on the next local day here, and the Wednesday after the second Tuesday
                # is not always in week 2, so both weeks are triggered - the early one just exits.
                $CalendarXml = "<ScheduleByMonthDayOfWeek><Weeks><Week>2</Week><Week>3</Week></Weeks><DaysOfWeek><Wednesday /></DaysOfWeek>$MonthsXml</ScheduleByMonthDayOfWeek>"
                $When = "on the second and third Wednesday of every month at $($Start.ToString('HH:mm'))$PacificNote, which is the local morning after Patch Tuesday"
            }
            else {
                $CalendarXml = "<ScheduleByMonthDayOfWeek><Weeks><Week>2</Week></Weeks><DaysOfWeek><Tuesday /></DaysOfWeek>$MonthsXml</ScheduleByMonthDayOfWeek>"
                $When = "on the second Tuesday of every month at $($Start.ToString('HH:mm'))$PacificNote"
                if ($PatchTuesday -and $Start.TimeOfDay -lt $PatchTuesday.TimeOfDay) {
                    Write-HostTimestamp "-ScheduleTime $($Start.ToString('HH:mm')) is earlier than $(([datetime]::Today.Add($PatchTuesday.TimeOfDay)).ToString('HH:mm')) (10:30 $($PatchTuesday.ZoneName)), so the task may run before that month's updates are published." -ForegroundColor Yellow
                }
            }
        }
    }

    $Exe = if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path -Path $PSHOME -ChildPath 'pwsh.exe' } else { Join-Path -Path $PSHOME -ChildPath 'powershell.exe' }
    $ArgumentString = Get-ScheduledTaskArgumentString
    $Action = New-ScheduledTaskAction -Execute $Exe -Argument $ArgumentString -WorkingDirectory (Split-Path -Parent $script:ScriptPath)
    if ($TaskUsername) {
        $Principal = New-ScheduledTaskPrincipal -UserId $TaskUsername -LogonType Password -RunLevel Highest
    } else {
        # SYSTEM needs no stored password and is already elevated for DISM.
        $Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    }
    $Settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Hours 8)

    $RegParams = @{
        TaskName    = $TaskName
        Trigger     = $Trigger
        Action      = $Action
        Principal   = $Principal
        Settings    = $Settings
        Description = 'Rebuilds an up-to-date Windows installation ISO (Windows-ISO-Updater). Skips the build when nothing has changed.'
        Force       = $true
        ErrorAction = 'Stop'
    }
    if ($TaskPassword) { $RegParams['Password'] = $TaskPassword }
    Register-ScheduledTask @RegParams | Out-Null

    if ($CalendarXml) {
        # Monthly triggers can only be set through XML; re-register after swapping the placeholder weekly trigger.
        $TaskXml = (Export-ScheduledTask -TaskName $TaskName) -replace '(?s)<ScheduleByWeek>.*?</ScheduleByWeek>', $CalendarXml
        $XmlRegParams = @{
            TaskName    = $TaskName
            Xml         = $TaskXml
            Force       = $true
            ErrorAction = 'Stop'
        }
        if ($TaskUsername) { $XmlRegParams['User'] = $TaskUsername }
        if ($TaskPassword) { $XmlRegParams['Password'] = $TaskPassword }
        Register-ScheduledTask @XmlRegParams | Out-Null
    }

    $PrincipalUser = if ($TaskUsername) { $TaskUsername } else { 'SYSTEM' }
    Write-HostTimestamp "Scheduled task '$TaskName' registered: runs $When as $PrincipalUser." -ForegroundColor Green
    Write-HostTimestamp "  Command: `"$Exe`" $ArgumentString"
    if (-not $TaskUsername) {
        Write-HostTimestamp '  It runs as SYSTEM, so every path it uses must be a local path SYSTEM can reach (not a mapped drive or a cloud-synced user folder).' -ForegroundColor Yellow
    }
    Write-HostTimestamp "  Each run compares the build stamp in $StampRoot and exits in a minute or two when nothing has changed."
    Write-HostTimestamp "  Remove it again with: -UnregisterScheduledTask -TaskName `"$TaskName`""
}
#endregion

#region oscdimg and the ADK
# Locates oscdimg.exe (from the Windows ADK Deployment Tools), which is required to recompile the ISO.
# Checks -OscdimgPath, a previously downloaded copy in the work folder, then PATH, then the standard ADK
# install locations. Returns the full path or $null.
function Find-Oscdimg {
    if ($OscdimgPath -and (Test-Path -LiteralPath $OscdimgPath)) { return (Resolve-Path -LiteralPath $OscdimgPath).Path }

    if (Test-Path -LiteralPath $OscdimgLocalPath) { return (Resolve-Path -LiteralPath $OscdimgLocalPath).Path }

    $OnPath = Get-Command 'oscdimg.exe' -ErrorAction SilentlyContinue
    if ($OnPath) { return $OnPath.Source }

    $Roots = @(
        ${env:ProgramFiles(x86)},
        $env:ProgramFiles
    ) | Where-Object { $_ }
    foreach ($Root in $Roots) {
        $Base = Join-Path $Root 'Windows Kits\10\Assessment and Deployment Kit\Deployment Tools'
        if (Test-Path $Base) {
            $Found = Get-ChildItem -Path $Base -Filter 'oscdimg.exe' -File -Recurse -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if ($Found) { return $Found.FullName }
        }
    }
    return $null
}

# Downloads a standalone oscdimg.exe from Microsoft's public symbol server (msdl.microsoft.com), which
# hosts the binary indexed by its PE TimeDateStamp + SizeOfImage - the technique described at
# https://pete.akeo.ie/2025/06/downloading-oscdimgexe-from-microsoft.html. This avoids installing the
# multi-hundred-MB Windows ADK just to get one ~140 KB executable. The symbol server only returns the
# file when the request carries a symbol-client User-Agent, so one is set explicitly. Because the URL
# pins one exact build, the download is verified against a known SHA-256 (the binary itself is not
# Authenticode signed) as well as its Microsoft version resource.
# Returns the path to the downloaded oscdimg.exe, or $null on failure.
function Get-OscdimgDownload {
    if (-not (Test-MicrosoftDownloadUrl -Url $OscdimgUrl)) {
        Write-HostTimestamp "  The oscdimg URL is not an official Microsoft URL. Refusing to download it: $OscdimgUrl" -ForegroundColor Red
        return $null
    }

    $ToolsDir = Split-Path -Parent $OscdimgLocalPath
    try {
        if (-not (Test-Path -LiteralPath $ToolsDir)) { New-Item -ItemType Directory -Path $ToolsDir -Force -ErrorAction Stop | Out-Null }
    }
    catch {
        Write-HostTimestamp "  Could not create the tools folder '$ToolsDir': $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }

    $Temp = "$OscdimgLocalPath.download"
    Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
    Write-HostTimestamp "  Downloading oscdimg.exe from the Microsoft symbol server: $OscdimgUrl"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $OscdimgUrl -OutFile $Temp -UseBasicParsing -UserAgent 'Microsoft-Symbol-Server/10.0.0.0' -ErrorAction Stop
    }
    catch {
        Write-HostTimestamp "  Download failed: $($_.Exception.Message)" -ForegroundColor Red
        Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
        return $null
    }

    if (-not (Test-Path -LiteralPath $Temp)) {
        Write-HostTimestamp '  The symbol server did not return a file.' -ForegroundColor Red
        return $null
    }

    # The symbol server answers a miss with a small HTML/text body, so confirm this really is a PE image.
    # Read the two "MZ" header bytes directly - Get-Content's byte switch differs between PS 5 and 7.
    $IsExe = $false
    try {
        $Stream = [System.IO.File]::OpenRead($Temp)
        try {
            $Header = New-Object byte[] 2
            $IsExe = ($Stream.Read($Header, 0, 2) -eq 2 -and $Header[0] -eq 0x4D -and $Header[1] -eq 0x5A)
        }
        finally { $Stream.Dispose() }
    }
    catch { }
    if (-not $IsExe) {
        Write-HostTimestamp '  The downloaded file is not a Windows executable. Discarding it.' -ForegroundColor Red
        Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
        return $null
    }

    # Only trust a binary that matches the pinned hash for this exact build. If the URL was overridden
    # (so the hash cannot match), fall back to checking the file's Microsoft version resource.
    if ($OscdimgSha256) {
        $Hash = (Get-FileHash -LiteralPath $Temp -Algorithm SHA256 -ErrorAction SilentlyContinue).Hash
        if ($Hash -ne $OscdimgSha256) {
            Write-HostTimestamp "  The downloaded oscdimg.exe does not match the expected SHA-256 (got $Hash). Discarding it." -ForegroundColor Red
            Write-HostTimestamp '  If you deliberately pointed -OscdimgUrl at a different build, pass the matching -OscdimgSha256 (or an empty string to skip this check).' -ForegroundColor Yellow
            Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
            return $null
        }
    }
    elseif ((Get-Item -LiteralPath $Temp).VersionInfo.CompanyName -notmatch '(?i)Microsoft') {
        Write-HostTimestamp '  The downloaded file is not a Microsoft binary. Discarding it.' -ForegroundColor Red
        Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
        return $null
    }

    try {
        Move-Item -LiteralPath $Temp -Destination $OscdimgLocalPath -Force -ErrorAction Stop
    }
    catch {
        Write-HostTimestamp "  Could not save oscdimg.exe to '$OscdimgLocalPath': $($_.Exception.Message)" -ForegroundColor Red
        Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
        return $null
    }

    # Clear the Mark of the Web so the downloaded binary is not blocked when it runs.
    Unblock-File -LiteralPath $OscdimgLocalPath -ErrorAction SilentlyContinue
    return $OscdimgLocalPath
}

# Downloads the Windows ADK bootstrapper and silently installs ONLY the Deployment Tools feature (which
# contains oscdimg.exe). Returns the oscdimg path on success, or $null.
function Install-AdkDeploymentTools {
    if (-not (Test-MicrosoftDownloadUrl -Url $AdkSetupUrl) -and $AdkSetupUrl -notmatch '(?i)^https://go\.microsoft\.com/') {
        Write-HostTimestamp "  The ADK setup URL is not an official Microsoft URL. Refusing to download it: $AdkSetupUrl" -ForegroundColor Red
        return $null
    }

    $Setup = Join-Path -Path $env:TEMP -ChildPath "adksetup_$(Get-Date -Format 'yyyyMMdd_HHmmss').exe"
    Write-HostTimestamp '  Downloading the Windows ADK setup bootstrapper from Microsoft...'
    if (-not (Get-FileDownload -Url $AdkSetupUrl -Destination $Setup)) {
        Write-HostTimestamp '  Could not download the ADK setup bootstrapper.' -ForegroundColor Red
        return $null
    }

    $Signature = Get-AuthenticodeSignature -LiteralPath $Setup -ErrorAction SilentlyContinue
    if ($Signature.Status -ne 'Valid' -or $Signature.SignerCertificate.Subject -notmatch '(?i)O=Microsoft Corporation') {
        Write-HostTimestamp "  The downloaded ADK setup is not validly signed by Microsoft (status: $($Signature.Status)). Discarding it." -ForegroundColor Red
        Remove-Item -LiteralPath $Setup -Force -ErrorAction SilentlyContinue
        return $null
    }
    Write-HostTimestamp '  Verified the ADK setup bootstrapper carries a valid Microsoft signature.' -ForegroundColor Green

    Write-HostTimestamp '  Installing the ADK Deployment Tools silently (this downloads a few hundred MB and takes a few minutes)...'
    try {
        $Proc = Start-Process -FilePath $Setup -ArgumentList @('/quiet', '/norestart', '/features', 'OptionId.DeploymentTools') -Wait -PassThru -ErrorAction Stop
        if ($Proc.ExitCode -ne 0) {
            Write-HostTimestamp "  ADK setup returned exit code $($Proc.ExitCode)." -ForegroundColor Yellow
        }
    }
    catch {
        Write-HostTimestamp "  ADK installation failed: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
    finally {
        Remove-Item -LiteralPath $Setup -Force -ErrorAction SilentlyContinue
    }

    return (Find-Oscdimg)
}

# What oscdimg's output says about the ISO it wrote: how many files and folders went in, and what writing each
# identical file only once (-o) saved. Any figure it did not print is $null.
function Get-OscdimgSummary {
    param([string[]]$Output)
    $Summary = [pscustomobject]@{ Files = $null; Directories = $null; SavedBytes = $null; SavedPercent = $null; Error = $null }
    foreach ($Line in $Output) {
        if ($Line -match 'Writing (\d+) files in (\d+) directories') {
            $Summary.Files = [int]$Matches[1]
            $Summary.Directories = [int]$Matches[2]
        }
        elseif ($Line -match 'Storage optimization saved \d+ files, (\d+) bytes \((\d+)% of image\)') {
            $Summary.SavedBytes = [long]$Matches[1]
            $Summary.SavedPercent = [int]$Matches[2]
        }
        elseif (-not $Summary.Error -and $Line -match '^\s*ERROR:\s*(.+)$') {
            $Summary.Error = $Matches[1].Trim()
        }
    }
    return $Summary
}

# oscdimg's output without its banner, empty lines and percentages, for the .log.
function Get-OscdimgLogLines {
    param([string[]]$Output)
    foreach ($Line in $Output) {
        foreach ($Part in ("$Line" -split '\r')) {
            $Text = $Part.Trim()
            if (-not $Text) { continue }
            if ($Text -match '^\d{1,3}% complete$') { continue }
            if ($Text -match '^(OSCDIMG \d|Copyright \(C\) Microsoft|Licensed only for producing)') { continue }
            $Text
        }
    }
}

# Runs oscdimg with a progress line instead of its own output, which otherwise lands on the console unformatted
# and never reaches the .log. The progress line shows the stage, then the percentage and how much of the ISO is
# written. Afterwards the console gets one line on what was written, and the .log gets the command and
# everything oscdimg said. Throws, with oscdimg's own error when it gave one, if the ISO was not written.
function Invoke-Oscdimg {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$Destination,
        [int]$Indent = -1
    )
    # Quoted the way the call operator quotes, so a path with spaces still reaches oscdimg as one argument.
    $Arguments = (@($ArgumentList | ForEach-Object { if ("$_" -match '\s' -and "$_" -notmatch '^".*"$') { "`"$_`"" } else { "$_" } })) -join ' '
    Write-CMTraceLog -Message "Running: `"$FilePath`" $Arguments"
    $Result = Invoke-WatchedProcess -FilePath $FilePath -Arguments $Arguments -WatchFile $Destination -Indent $Indent -Waiting 'Scanning the media' -Writing 'Writing the ISO' -GetPercent {
        param($Line)
        if ($Line -match '^\s*(\d{1,3})% complete') { [math]::Min(100, [int]$Matches[1]) }
    } -GetStage {
        param($Line)
        if ($Line -match '^Scanning source tree') { 'Scanning the media' }
        elseif ($Line -match '^Writing \d+ files') { 'Writing the ISO' }
    }
    $Lines = @(Get-OscdimgLogLines -Output $Result.Output)
    foreach ($Line in $Lines) { Write-CMTraceLog -Message "  oscdimg: $Line" }
    $Summary = Get-OscdimgSummary -Output $Lines

    if ($Result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Destination -PathType Leaf)) {
        # What it said is the only clue to why, so it goes to the console too.
        foreach ($Line in ($Lines | Select-Object -Last 8)) { Write-HostTimestamp "  oscdimg: $Line" -ForegroundColor Yellow }
        $Why = if ($Summary.Error) { ": $($Summary.Error)" } else { '' }
        if ($Result.ExitCode -ne 0) { throw "oscdimg returned exit code $($Result.ExitCode)$Why" }
        throw "oscdimg reported success but the ISO was not written$Why"
    }
    return $Summary
}

# The line a finished oscdimg run gets on the console, such as "985 files in 98 directories, 17 MB saved by
# writing identical files once".
function Format-OscdimgSummary {
    param($Summary)
    $Parts = @()
    if ($null -ne $Summary.Files) { $Parts += "$($Summary.Files) files in $($Summary.Directories) directories" }
    if ($Summary.SavedBytes -gt 0) {
        $Saved = if ($Summary.SavedBytes -ge 1GB) { '{0:N2} GB' -f ($Summary.SavedBytes / 1GB) } elseif ($Summary.SavedBytes -ge 1MB) { '{0:N0} MB' -f ($Summary.SavedBytes / 1MB) } else { '{0:N0} KB' -f ($Summary.SavedBytes / 1KB) }
        $Parts += "$Saved saved by writing identical files once"
    }
    return ($Parts -join ', ')
}
#endregion

#region Editions and output naming
# Returns the 8.3 short path for a file, avoiding spaces in paths passed to oscdimg's -bootdata argument.
function Get-ShortPath {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $Fso = New-Object -ComObject Scripting.FileSystemObject
        $Short = $Fso.GetFile($Path).ShortPath
        [System.Runtime.InteropServices.Marshal]::ReleaseComObject($Fso) | Out-Null
        if ($Short) { return $Short }
    }
    catch { }
    return $Path
}

# oscdimg's -bootdata value for a media folder. etfsboot.com boots it on legacy BIOS PCs and efisys.bin on
# UEFI ones, so both go in when both exist. Short paths because -bootdata breaks on a space. Returns $null
# when the folder has neither, which still builds an ISO but not a bootable one.
function Get-OscdimgBootData {
    param([Parameter(Mandatory)][string]$MediaRoot)

    $EtfsBoot = Join-Path -Path $MediaRoot -ChildPath 'boot\etfsboot.com'
    $EfiSys   = Join-Path -Path $MediaRoot -ChildPath 'efi\microsoft\boot\efisys.bin'
    if ((Test-Path -LiteralPath $EtfsBoot) -and (Test-Path -LiteralPath $EfiSys)) {
        return "2#p0,e,b$(Get-ShortPath -Path $EtfsBoot)#pEF,e,b$(Get-ShortPath -Path $EfiSys)"
    }
    if (Test-Path -LiteralPath $EfiSys) { return "1#pEF,e,b$(Get-ShortPath -Path $EfiSys)" }
    return $null
}

# Resolves a list of edition tokens (edition names, partial names, or index numbers) to the matching
# install.wim image indexes. Returns the distinct, sorted indexes that matched. Unmatched tokens are
# reported via the [ref]$Unmatched list so the caller can decide whether to fail.
function Resolve-EditionIndexes {
    param(
        [Parameter(Mandatory)][object[]]$Images,
        [Parameter(Mandatory)][string[]]$Tokens,
        [ref]$Unmatched
    )
    $Matched = New-Object System.Collections.Generic.List[int]
    $NoMatch = New-Object System.Collections.Generic.List[string]
    foreach ($Token in $Tokens) {
        # Batch launchers pass "-KeepEditions 1,3" as one string, so split each token on commas here too.
        foreach ($T in ("$Token".Trim() -split '\s*,\s*' | Where-Object { $_ -ne '' })) {
            $Found = $null
            if ($T -match '^\d+$') {
                $Found = $Images | Where-Object { $_.ImageIndex -eq [int]$T }
            }
            else {
                $Found = $Images | Where-Object { $_.ImageName -eq $T }
                if (-not $Found) { $Found = $Images | Where-Object { $_.ImageName -like "*$T*" } }
            }
            if ($Found) { $Found | ForEach-Object { [void]$Matched.Add([int]$_.ImageIndex) } }
            else { [void]$NoMatch.Add($T) }
        }
    }
    if ($Unmatched) { $Unmatched.Value = $NoMatch }
    return ($Matched | Sort-Object -Unique)
}

# Scores a Windows edition name so the "highest" edition can be picked automatically. Only Enterprise,
# Pro, and Home are considered (Enterprise > Pro > Home). Education and Workstation editions (including
# "Pro Education" and "Pro for Workstations") are deliberately excluded and scored lowest so they are
# never chosen when a plain Enterprise/Pro/Home edition is present. Within a tier, base editions are
# preferred over the "N" and "Single Language" variants.
# Windows Server is ranked the other way up, Standard over Datacenter: an installed Standard server can be
# upgraded to Datacenter in place with DISM /Set-Edition, but Datacenter can never be taken back down. The
# Desktop Experience still wins over the bare (Server Core) name, because that choice cannot be changed
# after installation in either direction.
function Get-EditionRank {
    param([string]$Name)
    $n = "$Name".ToLower()
    if ($n -match 'standard') { $Rank = 70 }
    elseif ($n -match 'datacenter') { $Rank = 50 }
    elseif ($n -match 'education|workstation') { $Rank = 5 }  # excluded tiers - lowest priority
    elseif ($n -match 'enterprise') { $Rank = 60 }
    elseif ($n -match 'pro') { $Rank = 40 }
    elseif ($n -match 'home|core|famille') { $Rank = 20 } # Famille is the French localized name for Home
    else { $Rank = 10 }
    if ($n -match 'desktop experience') { $Rank += 1 } # prefer the full server install over Server Core
    if ($n -match '(^|\s)n(\s|$)') { $Rank -= 2 }   # prefer base over "N" variants
    if ($n -match 'single language') { $Rank -= 1 } # prefer base over Single Language
    return $Rank
}

# Chooses the editions to keep when the user has not named any: Enterprise, Pro and Home on client media,
# whichever of them the media actually carries, so one ISO covers the business and consumer tiers. Server
# media keeps one, because its tiers are a licence choice rather than something the person at the keyboard
# picks during Setup.
function Select-DefaultEditions {
    param(
        [Parameter(Mandatory)][object[]]$Images,
        [switch]$ServerMedia
    )

    # Shorter names sort first, so a base edition beats its "N" and "Single Language" variants.
    $Ranked = @($Images |
            Sort-Object @{ Expression = { Get-EditionRank $_.ImageName }; Descending = $true },
            @{ Expression = { "$($_.ImageName)".Length } },
            @{ Expression = { [int]$_.ImageIndex } })
    if ($Ranked.Count -eq 0) { return @() }

    $Keep = New-Object System.Collections.Generic.List[object]
    if ($ServerMedia) {
        [void]$Keep.Add($Ranked[0])
    }
    else {
        # Highest tier first, so the top edition lands at index 1 after the re-export renumbers the image
        # and an answer file selecting by /IMAGE/INDEX still gets the edition it used to.
        foreach ($Tier in '(?i)enterprise', '(?i)pro', '(?i)home|core|famille') {
            $Best = $Ranked |
                Where-Object { "$($_.ImageName)" -match $Tier -and "$($_.ImageName)" -notmatch '(?i)education|workstation' } |
                Where-Object { $Keep.ImageIndex -notcontains [int]$_.ImageIndex } |
                Select-Object -First 1
            if ($Best) { [void]$Keep.Add($Best) }
        }
        # Media carrying none of the three (an Education- or LTSC-only build under another name) still
        # needs something to service.
        if ($Keep.Count -eq 0) { [void]$Keep.Add($Ranked[0]) }
    }
    return @($Keep | ForEach-Object { [int]$_.ImageIndex })
}

# Shortens a WIM edition name ("Windows 11 Pro") to the tag used in the output ISO file name.
function Get-EditionShortName {
    param([string]$Name)
    $n = "$Name".ToLower()
    # Server names carry no "Server Core" marker: the bare name IS Server Core, the other is the GUI.
    if ($n -match 'datacenter|standard') {
        # Not "DC", which reads as domain controller on a file called WinSrv2025_DC_x64.
        if ($n -match 'datacenter') { return 'Dtc' } else { return 'Std' }
    }
    # LTSC names all contain "enterprise" too, so this has to run before the plain Enterprise match below.
    if ($n -match 'ltsc') {
        if ($n -match 'iot') { return 'IoTLTSC' } else { return 'LTSC' }
    }
    if ($n -match 'enterprise') { return 'Ent' }
    if ($n -match 'education') { return 'Edu' }
    if ($n -match 'pro') { return 'Pro' }
    if ($n -match 'home|core|famille') { return 'Home' } # Famille is the French localized name for Home
    $Short = ($Name -replace '(?i)^\s*windows\s*\d+\s*', '') -replace '[^A-Za-z0-9]', ''
    if ($Short) { return $Short } else { return 'Windows' }
}

# Builds the default output ISO name, e.g. Win11_Pro_x64_enGB_26100.4061_20260815-1332.iso. The build/UBR
# comes from the serviced image when available (that is the only place the post-update revision is known),
# otherwise from the source image's version. Multiple kept editions are joined into a compound tag such as EntPro or StdDtc.
function Get-DefaultIsoName {
    param(
        [object[]]$Images,
        [int[]]$Indexes,
        [string]$BuildString,
        [string]$FallbackVersion,
        [string]$Architecture,
        [string]$Locale
    )

    $Kept = @($Images | Where-Object { $Indexes -contains [int]$_.ImageIndex })
    $Tags = @($Kept | ForEach-Object { Get-EditionShortName $_.ImageName } | Select-Object -Unique)
    $EditionTag = if ($Tags.Count -eq 1) { $Tags[0] } elseif ($Tags.Count -gt 1) { $Tags -join '' } else { 'Windows' }

    $BuildUbr = $null
    foreach ($Candidate in @($BuildString, $FallbackVersion)) {
        if ("$Candidate" -match '\b\d+\.\d+\.(\d+)\.(\d+)') { $BuildUbr = "$($Matches[1]).$($Matches[2])"; break }
    }
    $BuildNumber = if ("$BuildUbr" -match '^(\d+)') { [int]$Matches[1] } else { 0 }
    $WindowsTag =
        if ($script:EffectiveServer) { Get-ServerReleaseName -Build $BuildNumber }
        elseif ($BuildNumber -ge 22000) { 'Win11' }
        elseif ($BuildNumber -gt 0) { 'Win10' }
        else { 'Windows' }

    $Parts = @($WindowsTag, $EditionTag)
    if ($Architecture) { $Parts += ($Architecture -replace '[^A-Za-z0-9]', '') }
    if ($Locale) { $Parts += ($Locale -replace '[^A-Za-z0-9]', '') }
    if ($BuildUbr) { $Parts += $BuildUbr }
    $Parts += (Get-Date -Format 'yyyyMMdd-HHmm')
    return (($Parts -join '_') + '.iso')
}

# Builds the ISO's volume label from the generated file name, so the media describes itself the same way
# the file does. oscdimg writes no label unless -l is passed, and unlabelled media turns up as a generic
# "DVD_ROM" in File Explorer and in the Rufus volume label box.
function Get-IsoVolumeLabel {
    param(
        [Parameter(Mandatory)][string]$IsoFileName,
        [string]$Locale
    )

    # Windows shows 32 characters, and only A-Z, 0-9 and underscore survive every reader, so the build
    # timestamp is dropped (the label describes contents, not when it was made) and the rest is folded.
    $MaxLength = 32
    $Base = [System.IO.Path]::GetFileNameWithoutExtension($IsoFileName) -replace '_\d{8}-\d{4}$', ''
    $Label = ($Base.ToUpperInvariant() -replace '[^A-Z0-9]', '_') -replace '_+', '_'
    # A free-form locale tag (unlike the fixed architecture set) can't be matched by pattern, so the exact
    # value that went into the file name is passed in here to find and drop it.
    $LocaleTag = if ($Locale) { ($Locale -replace '[^A-Za-z0-9]', '').ToUpperInvariant() } else { $null }

    # Too long drops the architecture tag, then the locale tag (neither changes the release or the build,
    # the two things worth reading off a USB stick), then shortens the edition, so those two always survive.
    if ($Label.Length -gt $MaxLength) { $Label = $Label -replace '_(X64|X86|ARM64|AMD64)_', '_' }
    if ($Label.Length -gt $MaxLength -and $LocaleTag) { $Label = $Label -replace "_$([regex]::Escape($LocaleTag))_", '_' }
    if ($Label.Length -gt $MaxLength -and $Label -match '^([A-Z0-9]+)_([A-Z0-9]+)_(.+)$') {
        $Room = $MaxLength - ($Matches[1].Length + $Matches[3].Length + 2)
        if ($Room -ge 3) {
            $Label = '{0}_{1}_{2}' -f $Matches[1], $Matches[2].Substring(0, [Math]::Min($Matches[2].Length, $Room)), $Matches[3]
        }
    }
    if ($Label.Length -gt $MaxLength) { $Label = $Label.Substring(0, $MaxLength) }
    return $Label.Trim('_')
}
#endregion

#region Mount recovery
# Last resort for a mount that nothing in this session can release. At boot the WIM filter driver has not
# re-attached anything yet, so a task running as SYSTEM (which outranks the TrustedInstaller ACLs DISM
# leaves on the files) can clear the folder before anything claims it. The task deletes itself afterwards
# so a machine is never left with a stray task from a failed build.
function Register-MountCleanupTask {
    param([Parameter(Mandatory)][string[]]$Path)

    if (-not (Get-Command -Name Register-ScheduledTask -ErrorAction SilentlyContinue)) { return $false }

    $CleanupTaskName = 'Windows-ISO-Updater Mount Cleanup'
    $ToolsDir = Join-Path -Path $WorkRoot -ChildPath 'Tools'
    $CleanupScript = Join-Path -Path $ToolsDir -ChildPath 'Clear-StaleMount.ps1'
    $CleanupLog = Join-Path -Path $LogDir -ChildPath 'mount-cleanup.log'

    # Every mount folder goes in the list, not just the one that failed. By the time this runs the build is
    # long dead, so the siblings are stale too, and clearing them all is what makes the next run start clean.
    $Targets = New-Object System.Collections.Generic.List[string]
    foreach ($Item in @($Path) + @('Mount', 'WinREMount', 'BuildCheck' | ForEach-Object { Join-Path -Path $WorkRoot -ChildPath $_ })) {
        if ($Item -and -not ($Targets | Where-Object { $_ -ieq $Item })) { $Targets.Add($Item) }
    }
    $PathList = ($Targets | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ', '

    # Runs unattended at boot, so it leaves a log rather than failing silently. Everything here is the
    # teardown DISM should have done itself: strip the reparse point and attributes the WIM filter leaves
    # on a half-released mount, drop the registry entry that /Cleanup-Mountpoints skips when the mount is
    # too broken for DISM to recognise, and only then take ownership and delete.
    $EscCleanupLog    = $CleanupLog    -replace "'", "''"
    $EscCleanupScript = $CleanupScript -replace "'", "''"
    $EscCleanupTaskName = $CleanupTaskName -replace "'", "''"
    $Body = @"
`$ErrorActionPreference = 'SilentlyContinue'
Start-Transcript -Path '$EscCleanupLog' -Append | Out-Null
`$Targets = @($PathList)

foreach (`$Target in `$Targets) {
    if (-not (Test-Path -LiteralPath `$Target)) { continue }
    "Stripping reparse point and attributes from `$Target"
    & fsutil.exe reparsepoint delete "`$Target"
    & attrib.exe -R -S -H "`$Target" /S /D
}

# DISM's own list of mounts. An entry here that no longer matches reality is what makes every later mount
# fail, and it outlives both a reboot and /Cleanup-Mountpoints. Matched on any value holding the path
# rather than one named value, so a layout change cannot make this delete the wrong key.
`$MountedKey = 'HKLM:\SOFTWARE\Microsoft\WIMMount\Mounted Images'
foreach (`$Entry in (Get-ChildItem -LiteralPath `$MountedKey)) {
    `$Values = Get-ItemProperty -LiteralPath `$Entry.PSPath
    foreach (`$Prop in `$Values.PSObject.Properties) {
        if (`$Prop.Value -isnot [string]) { continue }
        foreach (`$Target in `$Targets) {
            if (`$Prop.Value.TrimEnd('\') -ieq `$Target.TrimEnd('\')) {
                "Removing orphaned WIMMount registration `$(`$Entry.PSChildName) for `$Target"
                Remove-Item -LiteralPath `$Entry.PSPath -Recurse -Force
            }
        }
    }
}

& dism.exe /English /Cleanup-Mountpoints

`$EmptyDir = Join-Path -Path `$env:TEMP -ChildPath 'wiso-empty'
New-Item -ItemType Directory -Path `$EmptyDir -Force | Out-Null
foreach (`$Target in `$Targets) {
    if (-not (Test-Path -LiteralPath `$Target)) { continue }
    "Taking ownership of `$Target and deleting it"
    & takeown.exe /F "`$Target" /A /R /D Y | Out-Null
    & icacls.exe "`$Target" /grant '*S-1-5-32-544:(OI)(CI)F' /T /C /Q | Out-Null
    # Nothing else here reaches the WinSxS paths past 260 characters, and /B uses backup privileges.
    & robocopy.exe `$EmptyDir `$Target /MIR /B /R:0 /W:0 /NFL /NDL /NJH /NJS /NP | Out-Null
    `$DeleteError = `$null
    Remove-Item -LiteralPath `$Target -Recurse -Force -ErrorVariable DeleteError
    if (Test-Path -LiteralPath `$Target) {
        `$Remaining = @(Get-ChildItem -LiteralPath `$Target -Recurse -Force).Count
        "STILL PRESENT: `$Target (`$Remaining items left) `$(if (`$DeleteError) { `$DeleteError[0].Exception.Message })"
    }
    else { "Removed `$Target" }
}
Remove-Item -LiteralPath `$EmptyDir -Recurse -Force

Stop-Transcript | Out-Null
Unregister-ScheduledTask -TaskName '$EscCleanupTaskName' -Confirm:`$false
Remove-Item -LiteralPath '$EscCleanupScript' -Force
"@

    try {
        New-Item -ItemType Directory -Path $ToolsDir -Force -ErrorAction Stop | Out-Null
        # Always Windows PowerShell runs it, and that reads a file without a byte-order mark as ANSI, so the mark
        # is written explicitly. PowerShell 7's -Encoding UTF8 leaves it out, which would garble non-ASCII paths.
        [System.IO.File]::WriteAllText($CleanupScript, $Body, (New-Object System.Text.UTF8Encoding $true))
        # SYSTEM runs this file, so nobody below Administrator may be able to rewrite it first.
        & icacls.exe "$CleanupScript" /inheritance:r /grant '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' /Q 2>&1 | Out-Null

        # The inbox Windows PowerShell, not $PSHOME, so the task does not depend on whichever host started this run.
        $Exe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $Action = New-ScheduledTaskAction -Execute $Exe -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$CleanupScript`""
        $Trigger = New-ScheduledTaskTrigger -AtStartup
        $Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $Settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
        Register-ScheduledTask -TaskName $CleanupTaskName -Trigger $Trigger -Action $Action -Principal $Principal `
            -Settings $Settings -Description 'One-shot cleanup of a stale DISM mount folder left behind by Windows-ISO-Updater. Removes itself after it runs.' `
            -Force -ErrorAction Stop | Out-Null
    }
    catch {
        Write-HostTimestamp "    Could not register the boot-time cleanup task: $($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }

    Write-HostTimestamp "    Registered the scheduled task '$CleanupTaskName' to clear it as SYSTEM at the next boot." -ForegroundColor Green
    Write-HostTimestamp "      It strips the reparse point, deletes the orphaned WIMMount registry entry, then takes ownership and deletes the folder, logging to $CleanupLog."
    return $true
}

# Finds broken mounts that belong to someone else. Neither /Cleanup-Mountpoints nor
# Clear-WindowsCorruptMountPoint can be scoped to a folder, and both release every corrupt mount on the
# machine, so checking first is the only way to keep a recovery here from wrecking another run under a
# different -WorkPath, or somebody's MDT or ADK session. A mount reporting Ok is left out because the
# global cleanups do not touch healthy mounts, and a status that cannot be read counts as at risk.
function Get-ForeignBrokenMount {
    $Root = $WorkRoot.TrimEnd('\')
    try {
        return @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object {
                $_.Path -and
                -not (($_.Path.TrimEnd('\') -ieq $Root) -or ($_.Path -ilike "$Root\*")) -and
                ("$($_.MountStatus)" -ne 'Ok')
            })
    }
    catch { return @() }
}

# Throws away a mount without letting DISM's errors escape. Dismount-WindowsImage raises a terminating
# COMException that -ErrorAction cannot suppress, so every discard has to be wrapped or it fills the
# transcript with stack traces from cleanup paths that already know the mount may be gone. -Escalate then
# walks dism.exe up from a plain discard, to re-attaching a mount abandoned by a dead process (which
# answers the managed call with "The request is not supported"), to dropping the registration outright for
# one that survived a reboot and can no longer be re-attached at all.
function Dismount-ImageDiscard {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$Escalate
    )

    try {
        Dismount-WindowsImage -Path $Path -Discard -ErrorAction Stop | Out-Null
        return $true
    }
    catch {
        if (-not $Escalate) { return $false }
        Write-HostTimestamp "      Discard failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # dism.exe reaches mounts the managed API will not touch, so ask it to discard before re-attaching
    # anything. Re-attaching a mount that did not need it is what turns a dormant mount back into a live one.
    Write-HostTimestamp '      Asking dism.exe to discard it...' -ForegroundColor Yellow
    & dism.exe /English /Unmount-Image "/MountDir:$Path" /Discard 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-HostTimestamp '      Released it.' -ForegroundColor Green
        return $true
    }
    $DiscardCode = $LASTEXITCODE

    Write-HostTimestamp ('      dism.exe could not discard it either (exit code 0x{0:X8}), re-attaching the mount first...' -f $DiscardCode) -ForegroundColor Yellow
    & dism.exe /English /Remount-Image "/MountDir:$Path" 2>&1 | Out-Null
    $RemountCode = $LASTEXITCODE
    if ($RemountCode -eq 0) {
        & dism.exe /English /Unmount-Image "/MountDir:$Path" /Discard 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-HostTimestamp '      Released it.' -ForegroundColor Green
            return $true
        }
        Write-HostTimestamp ('      It re-attached but still would not release (exit code 0x{0:X8}).' -f $LASTEXITCODE) -ForegroundColor Yellow
    }
    else {
        Write-HostTimestamp ('      It cannot be re-attached (exit code 0x{0:X8}), which is what a mount that outlived a reboot looks like.' -f $RemountCode) -ForegroundColor Yellow
    }

    # Nothing can revive this mount, so the registration itself is what has to go.
    $Foreign = @(Get-ForeignBrokenMount)
    if ($Foreign.Count -gt 0) {
        Write-HostTimestamp "      Not running /Cleanup-Mountpoints: it would also release $($Foreign.Count) broken mount(s) outside $WorkRoot." -ForegroundColor Yellow
        foreach ($Other in $Foreign) { Write-HostTimestamp "        $($Other.Path)" }
        Write-HostTimestamp '        Clear those yourself, or run this build with a -WorkPath nothing else is using.' -ForegroundColor Yellow
        return $false
    }

    Write-HostTimestamp '      Dropping the mount point registration instead...' -ForegroundColor Yellow
    & dism.exe /English /Cleanup-Mountpoints 2>&1 | Out-Null
    $StillMounted = @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.TrimEnd('\') -ieq $Path.TrimEnd('\') })
    if ($StillMounted.Count -eq 0) {
        Write-HostTimestamp '      Released it.' -ForegroundColor Green
        return $true
    }

    Write-HostTimestamp '      The mount is still registered with DISM.' -ForegroundColor Yellow
    return $false
}

# Deletes a directory that Administrator rights alone cannot touch. What DISM leaves behind when a mount
# is interrupted is owned by TrustedInstaller and carries the image's own ACLs, so Remove-Item fails with
# "You need permission from TrustedInstaller", and the WinSxS tree inside nests past 260 characters, which
# Windows PowerShell 5.1 cannot address at all. Well-known SIDs are used rather than account names so this
# still works on a non-English Windows.
function Remove-DirectoryForce {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $true }

    $TryRemove = {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        return (-not (Test-Path -LiteralPath $Path))
    }

    if (& $TryRemove) { return $true }

    Write-HostTimestamp "    Leftover files at $Path are locked down by TrustedInstaller, taking ownership of them..." -ForegroundColor Yellow
    & takeown.exe /F "$Path" /A /R /D Y 2>&1 | Out-Null
    & icacls.exe "$Path" /grant '*S-1-5-32-544:(OI)(CI)F' /T /C /Q 2>&1 | Out-Null
    & attrib.exe -R -S -H "$Path\*" /S /D 2>&1 | Out-Null
    if (& $TryRemove) {
        Write-HostTimestamp '    Removed them.' -ForegroundColor Green
        return $true
    }

    # Mirroring an empty folder over the target is the only thing here that walks paths longer than 260
    # characters, and /B uses backup privileges so whatever ACLs survived takeown stop mattering.
    Write-HostTimestamp '    Paths inside are too long for Remove-Item, emptying the folder with robocopy...' -ForegroundColor Yellow
    $EmptyDir = Join-Path -Path $env:TEMP -ChildPath ('wiso-empty-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $EmptyDir -Force -ErrorAction SilentlyContinue | Out-Null
    & robocopy.exe $EmptyDir $Path /MIR /B /R:0 /W:0 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
    Remove-Item -LiteralPath $EmptyDir -Recurse -Force -ErrorAction SilentlyContinue
    if (& $TryRemove) {
        Write-HostTimestamp '    Removed them.' -ForegroundColor Green
        return $true
    }

    # A handle held by the servicing stack usually goes away on its own a moment later.
    Start-Sleep -Seconds 3
    $DeleteError = $null
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable DeleteError
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-HostTimestamp '    Removed them.' -ForegroundColor Green
        return $true
    }
    if ($DeleteError) {
        Write-HostTimestamp "    It still will not delete: $($DeleteError[0].Exception.Message)" -ForegroundColor Yellow
    }
    return $false
}

# Ensures a mount directory is clean and ready to receive a fresh WIM mount. A previous run that crashed
# or was killed can leave an image still mounted (or a corrupt mount point) there, which makes the next
# Mount-WindowsImage fail. DISM tracks a mount by WIM file + index as well as by directory, so a mount
# left over at some other path still blocks the same index with "the specified image in the specified wim
# is already mounted for read/write access". Pass -ImagePath so both are released.
function Reset-MountDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$ImagePath
    )

    $Normalized = $Path.TrimEnd('\')
    $TargetWim = if ($ImagePath) {
        try { (Get-Item -LiteralPath $ImagePath -ErrorAction Stop).FullName } catch { $ImagePath }
    }
    else { $null }

    $FindStale = {
        try {
            @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object {
                    ($_.Path -and $_.Path.TrimEnd('\') -ieq $Normalized) -or
                    ($TargetWim -and $_.ImagePath -and $_.ImagePath -ieq $TargetWim)
                })
        }
        catch { @() }
    }

    foreach ($M in (& $FindStale)) {
        $Leaf = if ($M.ImagePath) { Split-Path $M.ImagePath -Leaf } else { 'image' }
        Write-HostTimestamp "    A previous run left $Leaf index $($M.ImageIndex) mounted at $($M.Path) - discarding it..." -ForegroundColor Yellow
        if ($M.Path) { Dismount-ImageDiscard -Path $M.Path -Escalate | Out-Null }
    }

    # Releases mounts whose directory was deleted from under DISM, the only way back from an orphaned mount.
    $ForeignBroken = @(Get-ForeignBrokenMount)
    if ($ForeignBroken.Count -gt 0) {
        Write-HostTimestamp "    Skipping the corrupt mount point cleanup: $($ForeignBroken.Count) broken mount(s) outside $WorkRoot would be released too." -ForegroundColor Yellow
        foreach ($Other in $ForeignBroken) { Write-HostTimestamp "      $($Other.Path)" }
    }
    else {
        try { Clear-WindowsCorruptMountPoint -ErrorAction SilentlyContinue | Out-Null } catch { }
    }

    # Clearing a corrupt mount point can make a mount that refused to discard discardable, so try once more.
    foreach ($M in (& $FindStale)) {
        if ($M.Path) { Dismount-ImageDiscard -Path $M.Path -Escalate | Out-Null }
    }

    $Stale = & $FindStale
    if ($Stale) {
        $Detail = ($Stale | ForEach-Object { "$(if ($_.ImagePath) { Split-Path $_.ImagePath -Leaf } else { 'image' }) index $($_.ImageIndex)" }) -join ', '
        if (Register-MountCleanupTask -Path $Path) {
            throw "An image is still mounted ($Detail) and nothing this script can do from a running session will release it. Reboot and start the build again - the cleanup task clears it on the way up."
        }
        throw "An image is still mounted ($Detail) and DISM will reject the next mount. Every automatic recovery has already been tried, including 'dism /Cleanup-Mountpoints'. Reboot, then run 'dism /Cleanup-Mountpoints' from an elevated prompt before starting the build again."
    }

    # Only safe once nothing is mounted here - deleting a tracked mount directory is what orphans it.
    if (-not (Remove-DirectoryForce -Path $Path)) {
        if (Register-MountCleanupTask -Path $Path) {
            throw "The mount folder $Path could not be deleted, even after taking ownership. Reboot and start the build again - the cleanup task clears it on the way up."
        }
        throw "The mount folder $Path still holds files from a failed run and could not be deleted, even after taking ownership. Reboot to release the handles, then start the build again."
    }
    New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
}
#endregion

#region Image servicing
# The percentage on one of DISM's progress-bar lines, such as "[=====      10.0%      ]", or $null for any
# other line. A comma is allowed as the decimal mark, because DISM formats it in the system's own locale.
function Get-DismPercent {
    param([string]$Line)
    if ($Line -notmatch '^\s*\[[=\s]*(\d{1,3})(?:[.,]\d+)?%[=\s]*\]\s*$') { return $null }
    return [math]::Min(100, [int]$Matches[1])
}

# The text beside DISM's progress bar. DISM's percentage can sit still for many minutes and then jump, so the
# time keeps counting to show the work is alive, and a long stretch at one percentage is called out before it
# can be mistaken for a hang.
function Format-DismProgressDetail {
    param(
        [int]$Percent,
        [TimeSpan]$Elapsed,
        [TimeSpan]$Unchanged,
        # How long since DISM last wrote to its log, or $null when there is no log to watch. Shown only once the
        # percentage has stalled, where it is the one sign left of whether DISM is still doing anything.
        [Nullable[TimeSpan]]$LogAge
    )
    $Taken = Format-Duration ([TimeSpan]::FromSeconds([math]::Floor($Elapsed.TotalSeconds)))
    $Log = ''
    if ($null -ne $LogAge) {
        # PowerShell hands over a Nullable already unwrapped, so .TotalSeconds is read directly, not through .Value.
        $Seconds = [math]::Max(0, [math]::Floor($LogAge.TotalSeconds))
        $Ago = if ($Seconds -lt 60) { "${Seconds}s" } else { Format-Duration ([TimeSpan]::FromSeconds($Seconds)) }
        # The log is checked once a second, so 0s means it grew since the last look: DISM is writing it right now.
        $Log = if ($Seconds -eq 0) { 'log being written' } else { "log written $Ago ago" }
    }
    if ($Percent -lt 0) { return "Working ($Taken$(if ($Log) { ", $Log" }))" }
    if ($Unchanged.TotalSeconds -ge 60) {
        # The log is the better sign of life, so when there is one it replaces how long the figure has stood still,
        # which reads like a hang to anyone who does not know DISM's percentage stalls as a matter of course.
        if ($Log) { return "$Taken, still working ($Log)" }
        return "$Taken, still working (at this percentage for $(Format-Duration ([TimeSpan]::FromSeconds([math]::Floor($Unchanged.TotalSeconds)))))"
    }
    return $Taken
}

# Whether the media's SetupHost.exe is the same build as the Setup engine (SetupCore.dll) it will run against, checked
# after Sync-SetupEngine. Nothing to compare against counts as a match.
function Test-SetupHostFitsEngine {
    param(
        [version]$SetupHost,
        [version]$Engine
    )
    if (-not $Engine -or -not $SetupHost) { return $true }
    return $SetupHost -eq $Engine
}

# Whether a file from boot.wim should replace the media's copy: only when it is a newer build, so a Setup Dynamic
# Update from the same month is left alone and nothing is ever downgraded. A file without a version to compare is
# never replaced. Only the build and revision are compared, because not every Setup file numbers itself 10.0.x.y:
# SetupPlatform is 1.<feature level>.<build>.<revision>, and a newer build can carry a lower feature level.
function Test-NewerFileVersion {
    param(
        [version]$Source,
        [version]$Destination
    )
    if (-not $Source -or -not $Destination) { return $false }
    if ($Source.Build -ne $Destination.Build) { return $Source.Build -gt $Destination.Build }
    return $Source.Revision -gt $Destination.Revision
}

# Brings the media's Setup engine up to the build of the one inside boot.wim index 2: every .exe, .dll and .mui under
# -From (boot.wim's sources folder) whose copy under -To is an older version replaces it. Files only one side has are
# left alone, as are files with no version, such as the compatibility data the Setup DU brings. The .mui files go too,
# because a resource file has to match the DLL it belongs to. Returns the relative paths it replaced.
function Sync-SetupEngine {
    param(
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To,
        # Reads a file's version. A parameter so the tests can stand in for real binaries.
        [scriptblock]$GetVersion = { param($Path) (Get-Item -LiteralPath $Path).VersionInfo.FileVersionRaw }
    )
    $Replaced = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $From) -or -not (Test-Path -LiteralPath $To)) { return $Replaced.ToArray() }
    $Base = (Get-Item -LiteralPath $From).FullName.TrimEnd('\')
    foreach ($File in @(Get-ChildItem -LiteralPath $From -File -Recurse -Force -ErrorAction SilentlyContinue)) {
        if ($File.Extension -notin '.exe', '.dll', '.mui') { continue }
        $Relative = $File.FullName.Substring($Base.Length + 1)
        $Dest = Join-Path -Path $To -ChildPath $Relative
        if (-not (Test-Path -LiteralPath $Dest -PathType Leaf)) { continue }
        if (-not (Test-NewerFileVersion -Source (& $GetVersion $File.FullName) -Destination (& $GetVersion $Dest))) { continue }
        Set-ItemProperty -LiteralPath $Dest -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
        Copy-Item -LiteralPath $File.FullName -Destination $Dest -Force -ErrorAction SilentlyContinue
        $Replaced.Add($Relative)
    }
    return $Replaced.ToArray()
}

# The size of a file another process is still writing, or -1 when it cannot be read. Read through a handle
# rather than the directory entry, which NTFS updates lazily for a file held open, so a growing log would
# otherwise look unchanged until DISM closed it.
function Get-LiveFileLength {
    param([string]$Path)
    if (-not $Path) { return -1 }
    try {
        $Stream = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try { return $Stream.Length } finally { $Stream.Dispose() }
    }
    catch { return -1 }
}

# Runs dism.exe and returns everything it printed, leaving $LASTEXITCODE as DISM set it. DISM redraws its
# progress bar with carriage returns, which ReadLine hands over as lines of their own, so the percentage is read
# off as it goes and shown on a progress line (see New-ProgressLine). The output is read asynchronously so the
# line is redrawn every second even while DISM prints nothing, which it can do for minutes at a time.
#
# With -FailureMessage it stands in for a DISM cmdlet called with -ErrorAction Stop: any exit code other than
# success or "restart needed" throws, with that message followed by DISM's error code and its own words.
function Invoke-Dism {
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [int]$Indent = -1,
        [string]$FailureMessage
    )

    $Info = New-Object System.Diagnostics.ProcessStartInfo
    $Info.FileName = 'dism.exe'
    # Quoted the way the call operator quotes, so a path with spaces still reaches DISM as one argument.
    $Info.Arguments = (@($ArgumentList | ForEach-Object { if ("$_" -match '\s' -and "$_" -notmatch '^".*"$') { "`"$_`"" } else { "$_" } })) -join ' '
    $Info.UseShellExecute = $false
    # Left sharing this console, so Ctrl+C stops DISM along with the script instead of leaving it running.
    $Info.CreateNoWindow = $false
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    # What PowerShell decodes a native command's output with, so DISM's words read as they did through a pipe.
    $Info.StandardOutputEncoding = [Console]::OutputEncoding
    $Info.StandardErrorEncoding = [Console]::OutputEncoding

    $Output = New-Object System.Collections.Generic.List[string]
    $Progress = New-ProgressLine -Indent $Indent
    $Percent = -1
    $ChangedAt = Get-Date
    # DISM writes its log throughout, including the long stretches where its percentage sits still, so the log
    # growing is shown as a sign of life. It is the /LogPath this call names, or DISM's shared default log.
    $LogArg = @($ArgumentList | Where-Object { "$_" -match '^/LogPath:' }) | Select-Object -Last 1
    $ActivityLog = if ($LogArg) { ("$LogArg" -replace '^/LogPath:', '').Trim('"') } else { Join-Path -Path $env:SystemRoot -ChildPath 'Logs\DISM\dism.log' }
    $LogLength = Get-LiveFileLength -Path $ActivityLog
    $LogChangedAt = Get-Date
    $Proc = $null
    try {
        $Proc = [System.Diagnostics.Process]::Start($Info)
        # Drained alongside, because a full stderr pipe would stall DISM.
        $ErrorText = $Proc.StandardError.ReadToEndAsync()
        $NextLine = $Proc.StandardOutput.ReadLineAsync()
        while ($true) {
            if ($NextLine.Wait(1000)) {
                $Line = $NextLine.Result
                if ($null -eq $Line) { break }
                $Output.Add($Line)
                $Found = Get-DismPercent -Line $Line
                if ($null -ne $Found -and $Found -ne $Percent) { $Percent = $Found; $ChangedAt = Get-Date }
                $NextLine = $Proc.StandardOutput.ReadLineAsync()
            }
            $Now = Get-Date
            $Length = Get-LiveFileLength -Path $ActivityLog
            if ($Length -ne $LogLength) { $LogLength = $Length; $LogChangedAt = $Now }
            $LogAge = if ($LogLength -ge 0) { $Now - $LogChangedAt } else { $null }
            Update-ProgressLine -State $Progress -Percent $Percent -Detail (Format-DismProgressDetail -Percent $Percent -Elapsed ($Now - $Progress.Start) -Unchanged ($Now - $ChangedAt) -LogAge $LogAge)
        }
        $Proc.WaitForExit()
        foreach ($Line in ($ErrorText.Result -split '\r?\n')) { if ($Line) { $Output.Add($Line) } }
        $global:LASTEXITCODE = $Proc.ExitCode
    }
    finally {
        Clear-ProgressLine -State $Progress
        if ($Proc) { $Proc.Dispose() }
    }

    if ($FailureMessage) { Assert-DismSuccess -Output $Output.ToArray() -ExitCode $LASTEXITCODE -FailureMessage $FailureMessage }
    return $Output.ToArray()
}

# Throws unless DISM ended in success or "restart needed", with the message followed by DISM's error code
# and its own account of what went wrong.
function Assert-DismSuccess {
    param(
        [object[]]$Output,
        [int]$ExitCode,
        [Parameter(Mandatory)][string]$FailureMessage
    )
    if ($ExitCode -eq 0 -or $ExitCode -eq 3010) { return }
    $Code = Get-DismErrorCode -Output $Output -ExitCode $ExitCode
    $Said = (@(Get-DismMessage -Output $Output) | Where-Object { $_ -notmatch '^Error:\s*0x' }) -join ' '
    throw "$FailureMessage (DISM error $Code)$(if ($Said) { ": $Said" })"
}

# Runs a program in the background and, while it works, shows how far it has got. For work that can go quiet
# for minutes at a time, so a line read from its output alone would sit still: a DISM commit says nothing
# while it scans the mounted image, and only reports a percentage once it starts writing.
#
# Two things are watched once a second. -WatchFile is a file the work writes into, and how much it has grown
# is shown. -GetPercent is handed each line the program has printed so far, and returns a percentage or
# $null. Once one turns up the line becomes a bar. Until then it shows -Waiting before the file starts to
# grow, and -Writing followed by the amount once it does. -GetStage is handed the same lines and returns a
# name for a line that starts a new stage of the work, or $null. The name then labels the line, and the bar
# starts again for that stage. Returns the exit code and everything the program printed. Anything that
# cannot be read just leaves the line showing the time taken.
function Invoke-WatchedProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$Arguments,
        [string]$WatchFile,
        [scriptblock]$GetPercent,
        [scriptblock]$GetStage,
        [string]$Waiting = 'Working',
        [string]$Writing = 'Writing',
        [int]$Indent = -1
    )

    # A file the program has yet to create counts from nothing, so it is shown growing once it appears.
    $StartSize = $null
    if ($WatchFile) { $StartSize = if (Test-Path -LiteralPath $WatchFile -PathType Leaf) { (Get-Item -LiteralPath $WatchFile).Length } else { [long]0 } }
    $OutFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('wiso_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.out')
    $ErrFile = "$OutFile.err"
    $Progress = New-ProgressLine -Indent $Indent
    # Both streams are read, because some programs print their percentage to stderr: oscdimg's "42% complete"
    # goes there while everything else it says goes to stdout.
    $Streams = @(
        @{ Path = $OutFile; ReadFrom = [long]0; Pending = '' }
        @{ Path = $ErrFile; ReadFrom = [long]0; Pending = '' }
    )
    $Percent = $null
    $Stage = $null
    $StageFrom = [long]0
    $Shown = $null
    $ShownAt = Get-Date
    try {
        $Proc = Start-Process -FilePath $FilePath -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput $OutFile -RedirectStandardError $ErrFile -ErrorAction Stop
        # Read once now, because without the handle the exit code can come back empty once the process is gone.
        $null = $Proc.Handle
        while (-not $Proc.WaitForExit(1000)) {
            $Written = [long]0
            if ($null -ne $StartSize) {
                try { $Written = [long](Get-Item -LiteralPath $WatchFile -ErrorAction Stop).Length - $StartSize } catch { }
            }
            # Whatever the program has printed since the last look. The last piece may be a line still being
            # written, so it is held back until the next look completes it.
            if ($GetPercent -or $GetStage) {
                foreach ($Source in $Streams) {
                    try {
                        $Stream = [System.IO.File]::Open($Source.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        try {
                            [void]$Stream.Seek($Source.ReadFrom, [System.IO.SeekOrigin]::Begin)
                            $Bytes = New-Object byte[] ([int][math]::Min(1MB, $Stream.Length - $Source.ReadFrom))
                            $Count = $Stream.Read($Bytes, 0, $Bytes.Length)
                            $Source.ReadFrom += $Count
                        }
                        finally { $Stream.Dispose() }
                        # A program writing UTF-16 leaves a NUL after every character, which would hide the digits.
                        $Pieces = ($Source.Pending + [System.Text.Encoding]::ASCII.GetString($Bytes, 0, $Count).Replace([string][char]0, '')) -split '[\r\n]'
                        $Source.Pending = $Pieces[-1]
                        for ($i = 0; $i -lt $Pieces.Count - 1; $i++) {
                            # A new stage starts its own bar from 0%, so the last stage's percentage is dropped, and
                            # from the second stage on, only what that stage itself writes is counted.
                            $NewStage = if ($GetStage) { & $GetStage $Pieces[$i] } else { $null }
                            if ($NewStage -and $NewStage -ne $Stage) {
                                if ($Stage) { $StageFrom = $Written }
                                $Stage = $NewStage
                                $Percent = $null
                                continue
                            }
                            $Found = if ($GetPercent) { & $GetPercent $Pieces[$i] } else { $null }
                            if ($null -ne $Found) { $Percent = $Found }
                        }
                    }
                    catch { }
                }
            }
            $Elapsed = Format-Duration ((Get-Date) - $Progress.Start)
            $Grown = $Written - $StageFrom
            $Amount = if ($Grown -ge 1GB) { '{0:N2} GB' -f ($Grown / 1GB) } elseif ($Grown -ge 1MB) { '{0:N0} MB' -f ($Grown / 1MB) } else { $null }
            if ("$Percent|$Stage" -ne $Shown) { $Shown = "$Percent|$Stage"; $ShownAt = Get-Date }
            if ($null -ne $Percent) {
                # Called out once it has sat long enough to look like a hang, as Format-DismProgressDetail does.
                $Unchanged = (Get-Date) - $ShownAt
                if ($Unchanged.TotalSeconds -ge 60) { $Elapsed = "$Elapsed, still working (at this percentage for $(Format-Duration ([TimeSpan]::FromSeconds([math]::Floor($Unchanged.TotalSeconds)))))" }
                $Detail = if ($Stage -and $Amount) { "${Stage}: $Amount written, $Elapsed" }
                          elseif ($Stage) { "$Stage, $Elapsed" }
                          elseif ($Amount) { "$Amount written, $Elapsed" }
                          else { $Elapsed }
                Update-ProgressLine -State $Progress -Percent $Percent -Detail $Detail
            }
            else {
                $Label = if ($Stage) { $Stage } else { $null }
                $Detail = if ($Amount) { "$(if ($Label) { $Label } else { $Writing }): $Amount so far ($Elapsed)" }
                          else { "$(if ($Label) { $Label } else { $Waiting }) ($Elapsed)" }
                Update-ProgressLine -State $Progress -Percent -1 -Detail $Detail
            }
        }
        $Proc.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $Proc.ExitCode
            Output   = @(Get-Content -LiteralPath $OutFile, $ErrFile -ErrorAction SilentlyContinue)
        }
    }
    finally {
        Clear-ProgressLine -State $Progress
        Remove-Item -LiteralPath $OutFile, $ErrFile -Force -ErrorAction SilentlyContinue
    }
}

# Export-WindowsImage, run through dism.exe so its progress can be shown. Throws if DISM fails.
function Export-WimImage {
    param(
        [Parameter(Mandatory)][string]$SourceImagePath,
        [Parameter(Mandatory)][int]$SourceIndex,
        [Parameter(Mandatory)][string]$DestinationImagePath,
        [ValidateSet('None', 'Fast', 'Max', 'Recovery')][string]$CompressionType = 'Max',
        [switch]$Setbootable,
        [int]$Indent = -1
    )
    $Arguments = @('/Export-Image', "/SourceImageFile:$SourceImagePath", "/SourceIndex:$SourceIndex",
        "/DestinationImageFile:$DestinationImagePath", "/Compress:$($CompressionType.ToLowerInvariant())")
    if ($Setbootable) { $Arguments += '/Bootable' }
    Invoke-Dism -ArgumentList $Arguments -Indent $Indent -FailureMessage "Could not export index $SourceIndex of $(Split-Path -Leaf $SourceImagePath)" | Out-Null
}

# Dismount-WindowsImage -Save, through dism.exe. Throws if DISM fails, leaving the image mounted for the
# caller's own discard-and-recover handling, as the cmdlet did.
#
# DISM says nothing for the first part of a commit, often minutes, while it scans the mounted image. Then it
# runs two stages, each with its own bar from 0 to 100%: "Saving image", which writes the changes into the
# .wim, and "Unmounting image". So it runs in the background with the image file it commits to watched as
# well, since the .wim grows as the changes are written back into it. The line shows "Preparing" during the
# scan, how much has been written once the file grows, and DISM's own bar, named for its stage, as soon as
# it reports one. /English keeps the stage names recognisable on a Windows in another language.
function Save-MountedImage {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$Indent = -1
    )
    $ImagePath = $null
    try {
        $Mounted = Get-WindowsImage -Mounted -ErrorAction Stop | Where-Object { "$($_.Path)".TrimEnd('\') -eq $Path.TrimEnd('\') } | Select-Object -First 1
        if ($Mounted) { $ImagePath = $Mounted.ImagePath }
    }
    catch { }   # without it the line still shows the time taken
    $Result = Invoke-WatchedProcess -FilePath 'dism.exe' -Arguments "/English /Unmount-Image /MountDir:`"$($Path.TrimEnd('\'))`" /Commit" -WatchFile $ImagePath -GetPercent { param($Line) Get-DismPercent -Line $Line } -GetStage {
        param($Line)
        switch -Regex ($Line) {
            '^\s*Saving image' { 'Saving the image' }
            '^\s*Unmounting image' { 'Unmounting' }
        }
    } -Waiting 'Preparing the commit' -Writing 'Writing the image' -Indent $Indent
    Assert-DismSuccess -Output $Result.Output -ExitCode $Result.ExitCode -FailureMessage "Could not commit and unmount the image at $Path"
}

# The names of the files inside a cabinet. An .msu is one too.
function Get-CabFileList {
    param([Parameter(Mandatory)][string]$Path)
    return @(& expand.exe -D "$Path" 2>$null | ForEach-Object {
            if ("$_" -match '(?i)\.(?:msu|cab):\s+(.+?)\s*$') { $Matches[1] }
        })
}

# Copies the servicing stack update packed inside a combined update out to $Destination and returns the .cab, or
# $null when the package carries none. Listed first rather than extracted with a wildcard, because pulling every
# cab out would unpack the multi-GB cumulative update as well.
function Expand-ServicingStack {
    param(
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$Destination
    )
    $Name = @(Get-CabFileList -Path $PackagePath | Where-Object { $_ -match '(?i)^ssu-.*\.cab$|servicingstack.*\.cab$' }) | Select-Object -First 1
    if (-not $Name) { return $null }
    New-Item -ItemType Directory -Path $Destination -Force -ErrorAction Stop | Out-Null
    & expand.exe -R "$PackagePath" "-F:$Name" "$Destination" | Out-Null
    return Get-Item -LiteralPath (Join-Path -Path $Destination -ChildPath $Name) -ErrorAction SilentlyContinue
}

# Whether a package is a servicing stack update on its own. Its file name does not say, so the root manifest is
# read, where a servicing stack's identity is Package_for_ServicingStack_<n>. A combined update is not one, since
# its stack is pulled out with Expand-ServicingStack instead.
function Test-StandaloneServicingStack {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$WorkDir
    )
    # No servicing stack update comes near this, and reading a manifest out of a cumulative update means
    # decompressing gigabytes to reach it.
    if ((Get-Item -LiteralPath $Path).Length -gt 300MB) { return $false }
    $Temp = Join-Path -Path $WorkDir -ChildPath ('ssucheck_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Path $Temp -Force -ErrorAction Stop | Out-Null
        $Cab = $Path
        if ($Path -match '(?i)\.msu$') {
            $Names = @(Get-CabFileList -Path $Path)
            if ($Names | Where-Object { $_ -match '(?i)^ssu-' }) { return $false }
            $Inner = $Names | Where-Object { $_ -match '(?i)\.cab$' -and $_ -notmatch '(?i)^wsusscan\.cab$' } | Select-Object -First 1
            if (-not $Inner) { return $false }
            & expand.exe -R "$Path" "-F:$Inner" "$Temp" | Out-Null
            $Cab = Join-Path -Path $Temp -ChildPath $Inner
            if (-not (Test-Path -LiteralPath $Cab)) { return $false }
        }
        $MumDir = Join-Path -Path $Temp -ChildPath 'mum'
        New-Item -ItemType Directory -Path $MumDir -Force -ErrorAction Stop | Out-Null
        & expand.exe -R "$Cab" '-F:update.mum' "$MumDir" | Out-Null
        $Mum = Join-Path -Path $MumDir -ChildPath 'update.mum'
        if (-not (Test-Path -LiteralPath $Mum)) { return $false }
        return [bool](Select-String -LiteralPath $Mum -Pattern 'Package_for_ServicingStack' -SimpleMatch -Quiet)
    }
    catch { return $false }
    finally { Remove-Item -LiteralPath $Temp -Recurse -Force -ErrorAction SilentlyContinue }
}

# Pulls the servicing stack update out of a combined SSU+LCU .msu and applies it on its own. Windows rejects
# a cumulative update with 0x800F0823 when the image's stack is older than the update needs, and DISM does
# not always take the stack out of the combined package by itself when servicing offline.
function Add-ServicingStack {
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$StageDir,
        [string]$LogPath
    )

    $SsuDir = Join-Path -Path $StageDir -ChildPath 'ssu'
    $LogArgs = @(if ($LogPath) { "/LogPath:$LogPath" })
    try {
        $Ssu = Expand-ServicingStack -PackagePath $PackagePath -Destination $SsuDir
        if (-not $Ssu) {
            Write-HostTimestamp '      No servicing stack package is bundled inside this update, so it cannot be applied on its own.' -ForegroundColor DarkYellow
            return $false
        }

        Write-HostTimestamp "      Applying the bundled servicing stack update first: $($Ssu.Name)" -ForegroundColor DarkYellow
        Invoke-Dism -ArgumentList (@("/Image:$MountDir", '/Add-Package', "/PackagePath:$($Ssu.FullName)") + $LogArgs) | Out-Null
        $SsuExit = $LASTEXITCODE
        if ($SsuExit -eq 0 -or $SsuExit -eq 3010) {
            Write-HostTimestamp '      Servicing stack updated.' -ForegroundColor Green
            return $true
        }
        # DISM often installs the bundled stack itself on the failed first pass, so finding it already there is
        # the stack being current, not a failure.
        if ($SsuExit -eq -2146498530) {
            Write-HostTimestamp '      The image already has this servicing stack.'
            return $true
        }
        Write-HostTimestamp "      The servicing stack update did not apply either (exit code $(Format-ExitCode $SsuExit))." -ForegroundColor DarkYellow
        return $false
    }
    catch {
        Write-HostTimestamp "      Could not extract the servicing stack from the update: $($_.Exception.Message)" -ForegroundColor DarkYellow
        return $false
    }
    finally {
        Remove-Item -LiteralPath $SsuDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Applies ONE update "group" to a mounted image using Microsoft's documented checkpoint-cumulative-update
# method. A group is an ordered set of related packages with the TARGET package LAST (e.g. [checkpoint, LCU]
# or just [.NET CU]).
#
# Per Microsoft (learn.microsoft.com/windows/deployment/update/catalog-checkpoint-cumulative-updates), the
# correct procedure is: place the target .msu AND all its prior checkpoint .msu files in a clean folder with
# no other .msu present, then run "DISM /Add-Package" with ONLY the latest (target) .msu as the sole target.
# DISM pulls the differentials it needs from the checkpoint files automatically. Adding a checkpoint as its
# own /PackagePath target is NOT supported and corrupts the image (STATUS_SXS_FILE_HASH_MISMATCH / 0x80070228).
#
# Returns $true if DISM reported success (or the package was already present), $false on a real failure.
# One line of the servicing story: which package was tried against which image and how it ended.
function Add-ServicingResult {
    param(
        [string]$Image,
        [string]$Package,
        [string]$Result,
        [string]$Detail,
        [string[]]$Checkpoints
    )
    if (-not $Image) { return }
    # Updates.Packages already lists each file, so a record names the KB and the two join on it.
    if ($Package -match '(?i)kb(\d{6,}).*\.(msu|cab)$') { $Package = "KB$($Matches[1])" }
    $Record = [ordered]@{ Image = $Image; Package = $Package; Result = $Result }
    if ($Checkpoints) { $Record['Checkpoints'] = @($Checkpoints) }
    if ($Detail) { $Record['Detail'] = $Detail }
    $script:TattooServicing.Add($Record)
}

# A discarded mount takes every package already applied to it along, so those records must stop saying Applied.
function Set-ServicingResultDiscarded {
    param([string[]]$Image)
    foreach ($Record in $script:TattooServicing) {
        if ($Image -contains "$($Record['Image'])" -and $Record['Result'] -eq 'Applied') {
            $Record['Result'] = 'Failed'
            $Record['Detail'] = 'Applied, then thrown away with the rest of the image after a later package left it unserviceable'
        }
    }
}

# The code DISM reported, as 0x followed by eight hex digits. Its own "Error: 0x..." line is preferred, because
# the exit code is sometimes a generic one, and the exit code is the fallback.
function Get-DismErrorCode {
    param(
        [object[]]$Output,
        [int]$ExitCode
    )
    $Found = @([regex]::Matches((@($Output) -join "`n"), '(?i)\bError:\s*0x([0-9a-f]{8})'))
    if ($Found.Count -gt 0) { return '0x' + $Found[$Found.Count - 1].Groups[1].Value.ToUpperInvariant() }
    if ($ExitCode) { return '0x{0:X8}' -f $ExitCode }
    return $null
}

# Plain words for the codes that turn up most when adding updates to an offline image. Anything else gets
# DISM's own message and log lines, which are printed either way.
function Get-DismErrorMeaning {
    param([string]$Code)
    switch ("$Code".ToUpperInvariant()) {
        '0X800F081E' { 'the package does not apply to this image, usually because it is for a different release, edition or architecture'; break }
        '0X800F0823' { 'the image needs a newer servicing stack before it can take this update'; break }
        '0X800F0922' { 'the package failed partway through installing, most often because the servicing stack is too old or the package is for a different release'; break }
        '0X800F0984' { 'a file this update patches is missing from the image, usually because the media was repacked or an earlier checkpoint update is missing'; break }
        '0X800F0831' { 'the image is missing an earlier update this one builds on'; break }
        '0X80070228' { "the image's files do not match their manifests, which usually means a repacked or UUP-built ISO rather than an official one"; break }
        '0X80073712' { "the image's component store is damaged"; break }
        '0X80073713' { 'one of the setup steps the update runs inside the image failed, so the image can no longer be serviced and has to be discarded'; break }
        '0X80070070' { 'there is not enough free disk space on the working drive'; break }
        '0X80070005' { 'access was denied, often because antivirus or another program is holding files in the mounted image'; break }
        '0X80070020' { 'another program has a file in the mounted image open, often antivirus, Explorer or the search indexer'; break }
        '0X8007000D' { 'the package file is damaged, so delete it from the download folder and run again to fetch a fresh copy'; break }
        '0X80070002' { 'DISM could not find a file it needed, such as the package itself or a checkpoint update staged with it'; break }
        default { $null }
    }
}

# DISM exit codes are HRESULTs, which print as a meaningless negative number in decimal.
function Format-ExitCode {
    param([int]$Code)
    if ($Code -lt 0) { return '0x{0:X8}' -f $Code }
    return "$Code"
}

# DISM says an image is past saving in words rather than with one code, and the code differs by failure. Once it
# has, nothing more may be applied to that mount and it must never be committed.
function Test-DismImageUnserviceable {
    param(
        [object[]]$Output,
        [string]$LogPath
    )
    $Pattern = '(?i)no longer serviceable|Discard (the modified|this Windows) image'
    if ((@($Output) -join "`n") -match $Pattern) { return $true }
    return [bool](@(Get-DismLogError -Path $LogPath -Last 50) | Where-Object { $_ -match $Pattern })
}

# Windows 10 updates carry an Extended Security Updates step that will not run in an offline image. It logs this
# as an Info line long before DISM gives up, so the errors at the end of the log never mention it. Only called
# after a failure, so reading the whole log costs nothing on a run that works.
function Test-DismEsuOfflineRefusal {
    param([string]$LogPath)
    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath)) { return $false }
    return [bool](Select-String -LiteralPath $LogPath -Pattern 'ESU: Offline is not supported' -SimpleMatch -List -ErrorAction SilentlyContinue)
}

# DISM's console output without its banner, progress bars and blank lines, which leaves its own account of what
# went wrong. The line that explains the failure often carries neither "error" nor a code, so nothing else is cut.
function Get-DismMessage {
    param([object[]]$Output)
    return @(@($Output) | ForEach-Object { "$_".Trim() } | Where-Object {
            $_ -and $_ -notmatch '^\[' -and
            $_ -notmatch '^(Deployment Image Servicing and Management tool|Version:|Image Version:|The DISM log file can be found)'
        } | Select-Object -Unique | Select-Object -Last 15)
}

# The Error lines from a DISM log, without the timestamp and padding that make them too wide to read on screen.
function Get-DismLogError {
    param(
        [string]$Path,
        [int]$Last = 10
    )
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $Lines = @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\S+ \S+, Error\s' })
    return @($Lines | ForEach-Object {
            $Text = ($_ -replace '^\S+ \S+, Error\s+', '') -replace '\s{2,}', ' '
            if ($Text.Length -gt 240) { $Text.Substring(0, 237) + '...' } else { $Text }
        } | Select-Object -Unique | Select-Object -Last $Last)
}

# Keeps the DISM log of a package that failed beside this run's own logs, named for the package and the image, so
# one Logs folder holds everything a bug report needs. Logs of packages that applied are not kept, because a
# cumulative update's can run to tens of megabytes. Returns the saved path, or $null.
function Save-DismLog {
    param(
        [string]$Path,
        [string]$Package,
        [string]$ImageLabel
    )
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $Folder = Join-Path -Path $LogDir -ChildPath "Windows-ISO-Updater_${LogStamp}_DISM"
        New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop | Out-Null
        # The KB alone, because the full file name carries a 40-character hash that would push the image off the end.
        if ($Package -match '(?i)kb(\d{6,})') { $Package = "KB$($Matches[1])" }
        $Name = (("$Package $ImageLabel".Trim() -replace '[^A-Za-z0-9.()-]+', '_') -replace '_+', '_').Trim('_')
        if (-not $Name) { $Name = 'package' }
        if ($Name.Length -gt 100) { $Name = $Name.Substring(0, 100) }
        $Destination = Join-Path -Path $Folder -ChildPath "$Name.log"
        $Count = 1
        while (Test-Path -LiteralPath $Destination) { $Count++; $Destination = Join-Path -Path $Folder -ChildPath "${Name}_$Count.log" }
        Copy-Item -LiteralPath $Path -Destination $Destination -ErrorAction Stop
        return $Destination
    }
    catch { return $null }
}

function Add-UpdateGroup {
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [Parameter(Mandatory)][object[]]$Group,
        [string]$Label = 'update package',
        [string]$ImageLabel,
        # DISM error codes that count as the package having done its job here, such as 0x8007007E when the
        # combined cumulative update goes into WinRE only to bring its servicing stack forward.
        [string[]]$AcceptErrorCode,
        [string]$AcceptedDetail
    )

    if (-not $Group -or $Group.Count -eq 0) { return $true }

    # The default label says nothing the package name does not, so it stays out of the build record.
    $RecordDetail = if ($Label -eq 'update package') { '' } else { $Label }
    # DISM reads these from the staging folder without being told, so the record has to say they were there.
    $Checkpoints = @()
    if ($Group.Count -gt 1) {
        $Checkpoints = @($Group[0..($Group.Count - 2)] | ForEach-Object {
            $Leaf = Split-Path -Leaf "$_"
            if ($Leaf -match '(?i)kb(\d{6,})') { "KB$($Matches[1])" } else { $Leaf }
        })
    }

    # Stage the whole group in a clean, isolated folder so DISM sees ONLY these files (no unrelated .msu).
    $Stage = Join-Path -Path $WorkRoot -ChildPath ('pkgstage_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Path $Stage -Force -ErrorAction Stop | Out-Null

        $Target = $null
        foreach ($Pkg in $Group) {
            $Dest = Join-Path -Path $Stage -ChildPath (Split-Path -Leaf $Pkg)
            Copy-Item -LiteralPath $Pkg -Destination $Dest -Force -ErrorAction Stop
            $Target = $Dest  # the group is ordered target-last, so the final file copied is the target
        }

        # A log of just this package, rather than the shared C:\Windows\Logs\DISM\dism.log every DISM call on the
        # machine appends to. Kept with the run's logs only if the package fails.
        $DismLog = Join-Path -Path $Stage -ChildPath 'dism.log'

        $Extra = if ($Group.Count -gt 1) { " (+$($Group.Count - 1) prior checkpoint file(s) staged alongside)" } else { '' }
        Write-HostTimestamp "      Applying ${Label}: $(Split-Path -Leaf $Target)$Extra"
        Write-HostTimestamp '      Running DISM /Add-Package with the target as the sole package (this can take several minutes)...'
        # Once a run, and only where the bar is drawn, since a log reader never sees it.
        if (-not $script:DismProgressNoteShown -and (Get-ConsoleWidth) -gt 0) {
            $script:DismProgressNoteShown = $true
            Write-HostTimestamp "      Note: DISM's percentage is only a rough guide. Depending on the update it can sit at one figure for many minutes and then jump, so the time beside it keeps counting while DISM works."
        }

        # One retry, because transient problems (a locked file, a busy servicing stack) often clear on a second
        # attempt. 0x800F0823 means the image needs a newer servicing stack, so the one bundled in the update goes
        # in before the retry. An image DISM calls unserviceable is never retried, because it cannot recover.
        $MaxAttempts = 2
        $StackBroughtForward = $false
        $Unserviceable = $false
        for ($Attempt = 1; $Attempt -le $MaxAttempts; $Attempt++) {
            $Output = Invoke-Dism -ArgumentList "/Image:$MountDir", '/Add-Package', "/PackagePath:$Target", "/LogPath:$DismLog"
            $ExitCode = $LASTEXITCODE

            if ($ExitCode -eq 0 -or $ExitCode -eq 3010) {
                Write-HostTimestamp '      Applied.' -ForegroundColor Green
                $AppliedDetail = if ($StackBroughtForward) { 'Applied after the servicing stack was brought forward (0x800F0823)' } else { $RecordDetail }
                Add-ServicingResult -Image $ImageLabel -Package (Split-Path -Leaf $Target) -Result 'Applied' -Detail $AppliedDetail -Checkpoints $Checkpoints
                return $true
            }
            if ($Output -match '0x800f081e') {
                Write-HostTimestamp '      Already present / not applicable - skipping.'
                Add-ServicingResult -Image $ImageLabel -Package (Split-Path -Leaf $Target) -Result 'Skipped' -Detail 'Already present or not applicable (0x800F081E)' -Checkpoints $Checkpoints
                return $true
            }
            if (Test-DismImageUnserviceable -Output $Output -LogPath $DismLog) {
                $Unserviceable = $true
                break
            }
            if ($AcceptErrorCode) {
                $Code = Get-DismErrorCode -Output $Output -ExitCode $ExitCode
                if ($Code -and @($AcceptErrorCode | Where-Object { $_ -ieq $Code }).Count -gt 0) {
                    Write-HostTimestamp "      Applied (DISM ended with $Code, which is expected here)." -ForegroundColor Green
                    Add-ServicingResult -Image $ImageLabel -Package (Split-Path -Leaf $Target) -Result 'Applied' -Detail $(if ($AcceptedDetail) { $AcceptedDetail } else { "Ended with $Code, expected here" }) -Checkpoints $Checkpoints
                    return $true
                }
            }

            if ($Attempt -lt $MaxAttempts) {
                if ($Output -match '0x800f0823') {
                    Write-HostTimestamp '      DISM /Add-Package failed with 0x800F0823: the image needs a newer servicing stack first.' -ForegroundColor DarkYellow
                    $StackBroughtForward = Add-ServicingStack -MountDir $MountDir -PackagePath $Target -StageDir $Stage -LogPath $DismLog
                    Write-HostTimestamp '      Retrying the update...' -ForegroundColor DarkYellow
                }
                else {
                    Write-HostTimestamp "      DISM /Add-Package failed (exit code $(Format-ExitCode $ExitCode)). Retrying once..." -ForegroundColor DarkYellow
                    Start-Sleep -Seconds 5
                }
            }
        }
        if ($Unserviceable) { $script:ImageUnserviceable = $true }

        $PackageName = Split-Path -Leaf $Target
        $Code = Get-DismErrorCode -Output $Output -ExitCode $ExitCode
        $Meaning = Get-DismErrorMeaning -Code $Code
        Write-HostTimestamp "      This package didn't apply: DISM error $Code$(if ($Meaning) { " - $Meaning" })." -ForegroundColor Yellow
        $Message = @(Get-DismMessage -Output $Output)
        if ($Message.Count -gt 0) {
            Write-HostTimestamp '      DISM said:' -ForegroundColor DarkYellow
            foreach ($Line in $Message) { Write-HostLog "        $Line" -ForegroundColor DarkYellow }
        }
        $LogErrors = @(Get-DismLogError -Path $DismLog)
        if ($LogErrors.Count -gt 0) {
            Write-HostTimestamp "      The errors DISM logged, last $($LogErrors.Count):" -ForegroundColor DarkYellow
            foreach ($Line in $LogErrors) { Write-HostLog "        $Line" }
        }
        $SavedLog = Save-DismLog -Path $DismLog -Package $PackageName -ImageLabel $ImageLabel
        if ($SavedLog) { Write-HostTimestamp "      DISM's full log for this package: $SavedLog" -ForegroundColor DarkYellow }
        else { Write-HostTimestamp '      Details are in C:\Windows\Logs\DISM\dism.log.' -ForegroundColor DarkYellow }
        $Detail = "DISM error $Code$(if ($Meaning) { ": $Meaning" })"
        Add-ServicingResult -Image $ImageLabel -Package $PackageName -Result 'Failed' -Detail $Detail -Checkpoints $Checkpoints
        # Most failures mention "Unattend.xml", which is a red herring, so the error code decides the advice.
        # One message each, so Write-HostTimestamp wraps them to the console instead of a fixed width.
        if ($Unserviceable) {
            $Discarded = 'Tip: DISM reports this image can no longer be serviced, so it will be discarded rather than saved, and this edition keeps exactly what the source media had.'
            if (Test-DismEsuOfflineRefusal -LogPath $DismLog) {
                Write-HostTimestamp "      $Discarded The update's Extended Security Updates step refuses to run on an offline image (it logged 'ESU: Offline is not supported'), so no ISO can carry this update and other media will not help. Windows installs it once setup finishes, through Windows Update or the after-setup answer file."
            }
            else {
                # 0x80073713 is ERROR_ADVANCED_INSTALLER_FAILED: one of the update's install-time steps failed.
                $Cause = if ($Code -eq '0x80073713') { "One of the setup steps the update runs inside the image failed. The DISM log names it on the line with 'Failed execution of queue item Installer'." }
                         else { 'Base media much older than the update, or media that was repacked, is the usual cause.' }
                Write-HostTimestamp "      $Discarded $Cause An untouched official Microsoft ISO resolves it when the media is at fault."
            }
        }
        elseif ($Output -match '0x800f0823') {
            Write-HostTimestamp '      Tip: 0x800F0823 means the image needs a newer servicing stack than it has, and the one bundled in this update did not take. Base media several years older than the update is the usual cause. Try newer media, or apply the standalone SSU for this release to the mounted image by hand before re-running.'
        }
        elseif ($Output -match '0x80070228') {
            Write-HostTimestamp "      Tip: this is typically the base image, not the update. The install.wim files did not match their manifests, which is common with repacked or UUP-built ISOs. A clean official Microsoft ISO usually resolves it."
        }
        return $false
    }
    catch {
        Write-HostTimestamp "      This package couldn't be staged/applied: $($_.Exception.Message)" -ForegroundColor DarkYellow
        Add-ServicingResult -Image $ImageLabel -Package (Split-Path -Leaf $Group[$Group.Count - 1]) -Result 'Failed' -Detail $_.Exception.Message -Checkpoints $Checkpoints
        return $false
    }
    finally {
        Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Injects the -DriverPath packages into a mounted image. Each .inf is added on its own rather than letting
# DISM recurse the folder, so one driver the image rejects cannot take the whole set down with it.
# Returns $true when every package went in.
function Add-ImageDrivers {
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [AllowEmptyCollection()][object[]]$InfFiles,
        [string]$ImageLabel
    )

    if (-not $InfFiles -or $InfFiles.Count -eq 0) { return $true }

    Write-HostTimestamp "    Injecting $($InfFiles.Count) driver package(s)..."
    $Added  = 0
    $Failed = New-Object System.Collections.Generic.List[string]
    foreach ($Inf in $InfFiles) {
        try {
            Add-WindowsDriver -Path $MountDir -Driver $Inf.FullName -ForceUnsigned:$AllowUnsignedDrivers -ErrorAction Stop | Out-Null
            $Added++
        }
        catch {
            [void]$Failed.Add($Inf.Name)
            Write-HostTimestamp "      $($Inf.Name): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    if ($Failed.Count -eq 0) {
        Write-HostTimestamp "      $Added driver package(s) added." -ForegroundColor Green
        Add-ServicingResult -Image $ImageLabel -Package "$Added driver package(s)" -Result 'Applied' -Detail 'Injected from -DriverPath'
        return $true
    }

    Write-HostTimestamp "      $Added added, $($Failed.Count) rejected. A rejected driver is usually unsigned, built for another architecture, or not a real driver package." -ForegroundColor Yellow
    if (-not $AllowUnsignedDrivers) {
        Write-HostTimestamp '      Pass -AllowUnsignedDrivers if the rejected ones are unsigned and you accept that risk.'
    }
    $Result = if ($Added -gt 0) { 'Partial' } else { 'Failed' }
    Add-ServicingResult -Image $ImageLabel -Package "$($InfFiles.Count) driver package(s)" -Result $Result -Detail "$Added added, rejected: $(($Failed | Select-Object -First 10) -join ', ')"
    return $false
}

# Deletes servicing residue from a mounted image before it is committed. Windows recreates all of it on
# first boot, and its size varies with how chatty DISM was, which is the main reason two builds from the
# same source ISO and the same update come out different sizes.
function Remove-ImageResidue {
    param([Parameter(Mandatory)][string]$MountDir)

    # Folder contents to clear, keeping the folder itself so nothing has to recreate it.
    $ClearFolders = @(
        'Windows\Logs\CBS'
        'Windows\Logs\DISM'
        'Windows\Logs\DPX'
        'Windows\Logs\MoSetup'
        'Windows\Logs\WindowsUpdate'
        'Windows\Temp'
        'Windows\SoftwareDistribution\Download'
    )
    # Whole items to remove.
    $DeleteItems = @('$WinREAgent')
    # None of these belong in clean Microsoft media, so finding one says the source ISO was built from a
    # captured image rather than downloaded from Microsoft. They are removed either way.
    $Suspect = @(
        'Windows.old'
        '$WINDOWS.~BT'
        '$WINDOWS.~WS'
        '$Recycle.Bin'
        'System Volume Information'
        'pagefile.sys'
        'hiberfil.sys'
        'swapfile.sys'
    )

    $FreedMB = 0
    $Found = New-Object System.Collections.Generic.List[string]
    $Stuck = New-Object System.Collections.Generic.List[string]

    # Get-ChildItem on a file path returns that file, so one expression sizes folders and files alike.
    $Measure = {
        param($Path)
        $Sum = (Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum
        if ($Sum) { return ($Sum / 1MB) }
        return 0
    }

    if (-not $StripImageResidue) {
        # Measured rather than removed, and written to the .log only: the console has no use for a hint on every
        # image, but the log can say what -StripImageResidue would have taken out of this one.
        $Parts = New-Object System.Collections.Generic.List[string]
        $LeftMB = 0
        foreach ($Relative in ($ClearFolders + $DeleteItems)) {
            $Full = Join-Path -Path $MountDir -ChildPath $Relative
            if (-not (Test-Path -LiteralPath $Full)) { continue }
            $MB = & $Measure $Full
            if ($MB -ge 0.1) { $LeftMB += $MB; $Parts.Add(('{0} {1:N1} MB' -f $Relative, $MB)) }
        }
        $Panther = Join-Path -Path $MountDir -ChildPath 'Windows\Panther'
        if (Test-Path -LiteralPath $Panther -PathType Container) {
            $MB = ((Get-ChildItem -LiteralPath $Panther -File -Recurse -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -in '.log', '.etl', '.evtx' } | Measure-Object -Property Length -Sum).Sum) / 1MB
            if ($MB -ge 0.1) { $LeftMB += $MB; $Parts.Add(('Windows\Panther logs {0:N1} MB' -f $MB)) }
        }
        $Found = @($Suspect | Where-Object { Test-Path -LiteralPath (Join-Path -Path $MountDir -ChildPath $_) })
        if ($Parts.Count -gt 0) {
            Write-CMTraceLog -Message ('Servicing residue left in place: {0:N0} MB ({1}). Windows recreates all of it on first boot, and -StripImageResidue removes it.' -f $LeftMB, ($Parts -join ', '))
        }
        else {
            Write-CMTraceLog -Message 'No servicing residue worth noting in this image.'
        }
        # Still on the console, because these come from the source image rather than from servicing, and ship in the ISO.
        if ($Found.Count -gt 0) {
            Write-HostTimestamp "    Found leftovers that clean Microsoft media never contains: $($Found -join ', '). They will ship in the ISO. -StripImageResidue removes them, but they mean the source image was captured from an installed machine." -ForegroundColor Yellow
        }
        return
    }

    foreach ($Relative in $ClearFolders) {
        $Full = Join-Path -Path $MountDir -ChildPath $Relative
        if (-not (Test-Path -LiteralPath $Full -PathType Container)) { continue }
        foreach ($Child in @(Get-ChildItem -LiteralPath $Full -Force -ErrorAction SilentlyContinue)) {
            # The image's TrustedInstaller permissions can defeat Remove-Item, so only count what really went.
            $ChildMB = & $Measure $Child.FullName
            Remove-Item -LiteralPath $Child.FullName -Recurse -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $Child.FullName)) { $FreedMB += $ChildMB }
        }
    }

    # Only the logs in Panther, because a captured image can keep the answer file that built it there.
    $Panther = Join-Path -Path $MountDir -ChildPath 'Windows\Panther'
    if (Test-Path -LiteralPath $Panther -PathType Container) {
        foreach ($Log in @(Get-ChildItem -LiteralPath $Panther -File -Recurse -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -in '.log', '.etl', '.evtx' })) {
            Remove-Item -LiteralPath $Log.FullName -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $Log.FullName)) { $FreedMB += ($Log.Length / 1MB) }
        }
    }

    foreach ($Relative in ($DeleteItems + $Suspect)) {
        $Full = Join-Path -Path $MountDir -ChildPath $Relative
        if (-not (Test-Path -LiteralPath $Full)) { continue }
        $Before = & $Measure $Full
        Remove-Item -LiteralPath $Full -Recurse -Force -ErrorAction SilentlyContinue
        # Windows.old is a full Windows tree, so parts of it can refuse to go and would otherwise be counted.
        $Survived = Test-Path -LiteralPath $Full
        $FreedMB += if ($Survived) { $Before - (& $Measure $Full) } else { $Before }
        if ($Suspect -contains $Relative) {
            $Found.Add($Relative)
            if ($Survived) { $Stuck.Add($Relative) }
        }
    }

    if ($Found.Count -gt 0) {
        Write-HostTimestamp "    Found leftovers that clean Microsoft media never contains: $($Found -join ', ')" -ForegroundColor Yellow
        Write-HostTimestamp '      These come from the source image, not from this build, so it was captured from an installed machine. Exclude them at capture time, or use official Microsoft media.' -ForegroundColor Yellow
    }
    if ($Stuck.Count -gt 0) {
        Write-HostTimestamp "      Could not fully remove $($Stuck -join ', '). The image's permissions denied it, so what is left will ship in the ISO." -ForegroundColor Yellow
    }
    if ($FreedMB -ge 1) {
        Write-HostTimestamp ('    Stripped {0:N0} MB of servicing residue (logs and temp files Windows recreates on first boot).' -f $FreedMB)
    }

    # Totalled across every image so the tattoo can state what this build removed.
    $script:TattooResidueMB += $FreedMB
    foreach ($Item in $Found) {
        if (-not $script:TattooResidueFound.Contains($Item)) { $script:TattooResidueFound.Add($Item) }
    }
}

# Committing a serviced winre.wim APPENDS the Safe OS delta instead of rebasing it, so the recovery image
# grows by far more than the update is worth and can outgrow the recovery partition Setup sizes at install
# time. Re-exporting rebuilds it from a single index, which is the only thing that reclaims that space.
function Optimize-WinReImage {
    param(
        [Parameter(Mandatory)][string]$WinReWim,
        [string]$ImageLabel = 'winre.wim'
    )
    if (-not (Test-RoomForExport -SourceImage $WinReWim -Label 'winre.wim')) { return }
    # Staged outside the mounted install.wim so a failed export can never be committed into the edition.
    $Temp = Join-Path -Path $WorkRoot -ChildPath 'winre_new.wim'
    try {
        if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue }
        $BeforeMB = (Get-Item -LiteralPath $WinReWim).Length / 1MB
        Write-HostTimestamp '      Re-exporting the recovery image to shrink it...'
        # Always Max, never -FastCompression: this image has to fit a fixed recovery partition, and at a few
        # hundred MB the compression time is irrelevant next to install.wim.
        Export-WimImage -SourceImagePath $WinReWim -SourceIndex 1 -DestinationImagePath $Temp -CompressionType Max
        Set-ItemProperty -LiteralPath $WinReWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
        # Copied rather than moved, because the destination lives inside a DISM projection of install.wim.
        Copy-Item -LiteralPath $Temp -Destination $WinReWim -Force -ErrorAction Stop
        $AfterMB = (Get-Item -LiteralPath $WinReWim).Length / 1MB
        Write-HostTimestamp ('      winre.wim: {0:N0} MB -> {1:N0} MB (saved {2:N0} MB).' -f $BeforeMB, $AfterMB, ($BeforeMB - $AfterMB)) -ForegroundColor Green
        Add-ServicingResult -Image $ImageLabel -Package 'Re-export' -Result 'Applied' -Detail ('{0:N0} MB -> {1:N0} MB' -f $BeforeMB, $AfterMB)
    }
    catch {
        Write-HostTimestamp "      The winre.wim re-export failed: $($_.Exception.Message). The serviced recovery image is used as it is." -ForegroundColor Yellow
        Add-ServicingResult -Image $ImageLabel -Package 'Re-export' -Result 'Failed' -Detail $_.Exception.Message
    }
    finally {
        Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
    }
}

# Every edition on one medium normally ships the same recovery image (winre.wim is WinPE, nothing in it is
# edition-specific), so the mount, the Safe OS DU, the /ResetBase and the re-export only have to happen for
# the first one. Keyed on the source hash rather than assumed, because media that really does carry a
# different recovery image per edition has to keep being serviced properly.
function Copy-CachedWinReImage {
    param(
        [Parameter(Mandatory)][string]$WinReWim,
        [string]$SourceHash
    )
    if (-not $SourceHash -or $SourceHash -ne $script:WinReCacheHash) { return $false }
    if (-not $script:WinReCachePath -or -not (Test-Path -LiteralPath $script:WinReCachePath)) { return $false }
    try {
        Set-ItemProperty -LiteralPath $WinReWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
        Copy-Item -LiteralPath $script:WinReCachePath -Destination $WinReWim -Force -ErrorAction Stop
        return $true
    }
    catch {
        Write-HostTimestamp "    The serviced recovery image could not be reused here: $($_.Exception.Message). This edition's own copy will be serviced instead." -ForegroundColor Yellow
        return $false
    }
}

# Keeps the serviced recovery image where the next edition can pick it up. Staged outside the mount,
# because the source lives inside a DISM projection that is about to be committed and torn down.
function Save-ServicedWinReImage {
    param(
        [Parameter(Mandatory)][string]$WinReWim,
        [string]$SourceHash
    )
    if (-not $SourceHash) { return }
    $Cache = Join-Path -Path $WinReCacheDir -ChildPath 'winre_serviced.wim'
    try {
        New-Item -ItemType Directory -Path $WinReCacheDir -Force -ErrorAction Stop | Out-Null
        Copy-Item -LiteralPath $WinReWim -Destination $Cache -Force -ErrorAction Stop
        $script:WinReCachePath = $Cache
        $script:WinReCacheHash = $SourceHash
    }
    catch {
        # Not fatal, the remaining editions just each do the work themselves.
        Write-HostTimestamp "      The serviced recovery image could not be kept for the other editions: $($_.Exception.Message)"
    }
}

# The build a recovery image is at, read straight from the WIM header so nothing has to be mounted.
# Trustworthy here in a way it is not for install.wim: winre.wim is rebuilt and re-stamped by the Safe OS
# Dynamic Update rather than patched in place, so its header follows what is actually inside it.
function Get-WinReVersion {
    param([Parameter(Mandatory)][string]$WinReWim)

    $Info = try { Get-WindowsImage -ImagePath $WinReWim -Index 1 -ErrorAction Stop } catch { $null }
    if (-not $Info) { return $null }
    $Build = [int]$Info.Build
    $Ubr   = [int]$Info.SPBuild
    # Some media leaves Build and SPBuild empty and fills only the combined version string.
    if ($Build -le 0 -and "$($Info.Version)" -match '^\d+\.\d+\.(\d+)\.(\d+)$') {
        $Build = [int]$Matches[1]
        $Ubr   = [int]$Matches[2]
    }
    if ($Build -le 0) { return $null }
    return [pscustomobject]@{ Build = $Build; Ubr = $Ubr; Version = "10.0.$Build.$Ubr" }
}

# Answers "is servicing this recovery image going to change anything" WITHOUT mounting it, which is the
# whole point: the mount, the /ResetBase and the re-export are the expensive part, not the update itself.
# Returns $true only when it can positively prove the image is already there, because wrongly skipping
# would silently ship a stale recovery environment.
function Test-WinReAlreadyCurrent {
    param(
        [Parameter(Mandatory)][string]$WinReWim,
        [string]$KbNumber,
        [psobject]$Version
    )
    if (-not $KbNumber) { return $false }
    # Cached because this runs once per serviced edition and the answer cannot change mid-build. An empty
    # table is the "asked and the page did not say" marker, so the lookup is not retried.
    if ($null -eq $script:SafeOsTargets) {
        $script:SafeOsTargets = Get-KbTargetBuilds -KbNumber $KbNumber
        if (-not $script:SafeOsTargets) { $script:SafeOsTargets = @{} }
    }
    if ($script:SafeOsTargets.Count -eq 0) { return $false }

    if (-not $Version) { $Version = Get-WinReVersion -WinReWim $WinReWim }
    if (-not $Version -or $Version.Ubr -le 0 -or -not $script:SafeOsTargets.ContainsKey($Version.Build)) { return $false }

    $TargetUbr = [int]$script:SafeOsTargets[$Version.Build]
    if ($TargetUbr -le 0 -or $Version.Ubr -lt $TargetUbr) { return $false }
    Write-HostTimestamp "    The recovery image is already at $($Version.Version) and KB$KbNumber delivers 10.0.$($Version.Build).$TargetUbr, so it is left as it is." -ForegroundColor Green
    return $true
}
#endregion

#region Image inspection and final report
# Unloads a hive `reg.exe load`-ed by Get-MountedImageBuild/Get-MountedImageLocale, retrying once because
# the handle release can be delayed rather than permanent. Warns loudly instead of failing silently,
# because a hive left loaded under the host's HKLM at commit time ships an orphaned GUID key in the ISO.
function Dismount-RegistryHive {
    param([Parameter(Mandatory)][string]$Hive)

    [gc]::Collect(); [gc]::WaitForPendingFinalizers()
    & reg.exe unload $Hive *> $null
    if ($LASTEXITCODE -eq 0) { return }

    Write-HostTimestamp "    $Hive did not unload on the first try. Waiting for the handle to clear before retrying..." -ForegroundColor Yellow
    Start-Sleep -Milliseconds 500
    [gc]::Collect(); [gc]::WaitForPendingFinalizers()
    & reg.exe unload $Hive *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-HostTimestamp "    $Hive is still loaded under the host's HKLM and could not be released. Do not commit the mount until this hive is confirmed unloaded, or the ISO ships an orphaned hive-mount key." -ForegroundColor Red
    }
}

# Reads the exact build (with UBR) out of an ALREADY-MOUNTED image's offline SOFTWARE hive.
# Returns a version string, or $null if the hive could not be read.
function Get-MountedImageBuild {
    param([Parameter(Mandatory)][string]$MountPath)

    $Hive = 'HKLM\WISO_BUILD'
    $SoftwareHive = Join-Path $MountPath 'Windows\System32\config\SOFTWARE'
    if (-not (Test-Path -LiteralPath $SoftwareHive)) { return $null }
    try {
        & reg.exe load $Hive $SoftwareHive *> $null
        if ($LASTEXITCODE -ne 0) { return $null }
        try {
            $Cv = Get-ItemProperty -Path "Registry::$Hive\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop
            return "10.0.$($Cv.CurrentBuildNumber).$($Cv.UBR)$(if ($Cv.DisplayVersion) { " ($($Cv.DisplayVersion))" })"
        }
        finally {
            Dismount-RegistryHive -Hive $Hive
        }
    }
    catch { return $null }
}

# Reads the shipped display language out of an ALREADY-MOUNTED image's offline DEFAULT user hive
# (Control Panel\International\LocaleName), the same source HKEY_USERS\.DEFAULT exposes live.
# Returns a culture name such as "en-US", or $null if the hive could not be read.
function Get-MountedImageLocale {
    param([Parameter(Mandatory)][string]$MountPath)

    $Hive = 'HKLM\WISO_LOCALE'
    $DefaultHive = Join-Path $MountPath 'Windows\System32\config\default'
    if (-not (Test-Path -LiteralPath $DefaultHive)) { return $null }
    try {
        & reg.exe load $Hive $DefaultHive *> $null
        if ($LASTEXITCODE -ne 0) { return $null }
        try {
            $Intl = Get-ItemProperty -Path "Registry::$Hive\Control Panel\International" -ErrorAction Stop
            if (-not $Intl.LocaleName) { return $null }
            return $Intl.LocaleName
        }
        finally {
            Dismount-RegistryHive -Hive $Hive
        }
    }
    catch { return $null }
}

# Mounts a WIM read-only just long enough to read its true build/UBR, because the WIM header's SPBuild is
# stale on some Microsoft media and the SOFTWARE hive is the only trustworthy source. Costs a few minutes.
# Returns a version string, or $null if it could not be read.
function Get-WimBuildViaMount {
    param(
        [Parameter(Mandatory)][string]$WimPath,
        [int]$Index = 1
    )

    # Every caller runs before servicing, so the answer cannot change within a run and one mount covers them all.
    $CacheKey = "$WimPath|$Index"
    if ($script:WimBuildCache.ContainsKey($CacheKey)) { return $script:WimBuildCache[$CacheKey] }

    $Mnt = Join-Path -Path $WorkRoot -ChildPath 'BuildCheck'
    $Build = $null
    try {
        Reset-MountDirectory -Path $Mnt -ImagePath $WimPath
        Mount-WindowsImage -ImagePath $WimPath -Index $Index -Path $Mnt -ReadOnly -ErrorAction Stop | Out-Null
        $Build = Get-MountedImageBuild -MountPath $Mnt
    }
    catch { }
    finally {
        Dismount-ImageDiscard -Path $Mnt | Out-Null
        # Removing a directory DISM still tracks as mounted is what orphans a mount point, so leave it
        # alone if the discard above did not take.
        if (-not (Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.TrimEnd('\') -ieq $Mnt.TrimEnd('\') })) {
            Remove-Item -LiteralPath $Mnt -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    $script:WimBuildCache[$CacheKey] = $Build
    return $Build
}

# Reports the editions (indexes) inside the finished install.wim and the exact OS build. The build number
# (including the revision/UBR set by the cumulative update) isn't stored in the WIM header, so it comes from
# the image's offline SOFTWARE hive - reusing the value captured during servicing, or mounting read-only if
# there is none (mounting a finished image, especially a recovery-compressed .esd, costs several minutes).
function Show-FinalImageInfo {
    param(
        [Parameter(Mandatory)][string]$WimPath,
        [string]$FallbackBuildString = ''
    )

    $Images = $null
    try { $Images = @(Get-WindowsImage -ImagePath $WimPath -ErrorAction Stop) } catch { }
    if (-not $Images -or $Images.Count -eq 0) {
        Write-HostTimestamp '  Could not read the final image information.'
        return
    }

    Write-HostTimestamp 'Editions (indexes) in the final ISO:' -ForegroundColor Cyan
    foreach ($Img in $Images) { Write-HostLog ("    [{0}] {1}" -f $Img.ImageIndex, $Img.ImageName) }

    # Read the exact build (with UBR) from the first index's SOFTWARE hive.
    $BuildStr = if ($script:FinalBuildString) { $script:FinalBuildString }
                elseif ($FallbackBuildString) { $FallbackBuildString }
                else { $null }

    if ($BuildStr) { Write-HostTimestamp "Final OS build: $BuildStr" -ForegroundColor Cyan }
    else { Write-HostTimestamp "Final OS build: $($Images[0].Version) (revision unavailable)" -ForegroundColor Cyan }

    # Same offline-read-else-media-language fallback already used for the ISO name and tattoo.
    $LocaleStr = if ($script:FinalImageLocale) { $script:FinalImageLocale }
                 elseif ($script:MediaLanguage) { "$script:MediaLanguage (media language, offline read unavailable)" }
                 else { 'unknown' }
    Write-HostTimestamp "Image locale  : $LocaleStr" -ForegroundColor Cyan
}

# Records how big an image is at this moment. The first sample under a label is kept as the starting size
# and every later one replaces the finishing size, so a caller never has to know which stage it is in.
function Add-WimSizeSample {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$Path
    )

    $Item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $Item) { return }
    $Entry = $script:WimSizes | Where-Object { $_.Label -eq $Label } | Select-Object -First 1
    if ($Entry) {
        $Entry.After     = $Item.Length
        $Entry.AfterName = $Item.Name
        return
    }
    $script:WimSizes.Add([pscustomobject]@{
        Label      = $Label
        BeforeName = $Item.Name
        AfterName  = $Item.Name
        Before     = $Item.Length
        After      = $Item.Length
    })
}

# Shows what servicing did to the size of each image. Growth is the normal outcome and not a problem: a
# cumulative update adds more than /StartComponentCleanup /ResetBase and the re-export can take back.
function Show-WimSizeComparison {
    if ($script:WimSizes.Count -eq 0) { return }

    $Rows = @(foreach ($Wim in $script:WimSizes) {
        # Media that ships install.esd starts as one, and -CompressEsd ends as one, so a row that changes format
        # names both files rather than one misleading name.
        $Name =
            if ($Wim.AfterName -ne $Wim.BeforeName) { "$($Wim.BeforeName) -> $($Wim.AfterName)" }
            elseif ($Wim.BeforeName -like '*.esd') { $Wim.BeforeName }
            else { $Wim.Label }
        [pscustomobject]@{
            Name   = $Name
            Before = $Wim.Before / 1MB
            After  = $Wim.After / 1MB
            Delta  = ($Wim.After - $Wim.Before) / 1MB
        }
    })
    $Rows += [pscustomobject]@{
        Name   = 'Total'
        Before = ($Rows | Measure-Object -Property Before -Sum).Sum
        After  = ($Rows | Measure-Object -Property After -Sum).Sum
        Delta  = ($Rows | Measure-Object -Property Delta -Sum).Sum
    }

    $NameWidth = ($Rows | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum
    Write-HostTimestamp 'Image sizes, as extracted and as shipped:' -ForegroundColor Cyan
    foreach ($Row in $Rows) {
        if ($Row.Name -eq 'Total') { Write-HostLog ('  ' + ('-' * ($NameWidth + 42))) }
        $Change = '{0}{1:N0} MB' -f $(if ($Row.Delta -ge 0) { '+' } else { '-' }), [math]::Abs($Row.Delta)
        Write-HostLog ("  {0,-$NameWidth}  {1,9:N0} MB -> {2,9:N0} MB  {3,10}" -f $Row.Name, $Row.Before, $Row.After, $Change)
    }
    # An install.esd is far more tightly compressed than the install.wim it is turned into, so on ESD media most
    # of the difference is the change of format, and the editions left out of the export, rather than the updates.
    if (@($script:WimSizes | Where-Object { $_.BeforeName -like '*.esd' -and $_.AfterName -like '*.wim' }).Count -gt 0) {
        Write-HostLog '  The media shipped install.esd, which is compressed far more tightly than install.wim, so most of that change is the format. -CompressEsd ships install.esd again.'
    }
    # Spaced after rather than before, so the next step's heading does not follow straight on.
    Write-Host $LineBreak
}

# Records the build of an edition's recovery image. As with the sizes, the first call under a label is
# what it started at and every later one is where it ended up.
function Add-WinReVersionSample {
    param(
        [Parameter(Mandatory)][string]$Label,
        [string]$Version
    )

    if (-not $Version) { return }
    $Entry = $script:WinReVersions | Where-Object { $_.Label -eq $Label } | Select-Object -First 1
    if ($Entry) {
        $Entry.After = $Version
        return
    }
    $script:WinReVersions.Add([pscustomobject]@{ Label = $Label; Before = $Version; After = $Version })
}

# What recovery environment the finished media ships, per edition. Worth stating outright: it is the one
# part of a Windows image that stock media leaves years behind, and nothing else on the ISO records it.
function Show-WinReVersions {
    if ($script:WinReVersions.Count -eq 0) { return }

    $NameWidth = ($script:WinReVersions | ForEach-Object { $_.Label.Length } | Measure-Object -Maximum).Maximum
    Write-HostTimestamp 'Recovery image (WinRE) build, per edition:' -ForegroundColor Cyan
    foreach ($Entry in $script:WinReVersions) {
        $Change = if ($Entry.After -ne $Entry.Before) { "$($Entry.Before) -> $($Entry.After)" } else { "$($Entry.After) (unchanged)" }
        Write-HostLog ("  {0,-$NameWidth}  {1}" -f $Entry.Label, $Change)
    }
    # Spaced after rather than before, so it sits under the step above it like the step's own lines do.
    Write-Host $LineBreak
}

#endregion

#region Build tattoo
# The stamp lives on the build machine, which is no help to whoever is holding the ISO a year from now.
# The tattoo is the same story written onto the media itself, so the finished ISO explains itself.

# The parameters this run was started with, rebuilt as a command line. Only what was passed on the command
# line appears, so defaults stay out of it and the answer file's contents are never reproduced here.
function Get-ScriptCommandLine {
    $Arguments = New-Object System.Collections.Generic.List[string]
    $Arguments.Add((Split-Path -Leaf $script:ScriptPath))
    foreach ($Name in @($script:ScriptBoundParameters.Keys)) {
        # This text is written onto the media, so a password must never reach it.
        if ($Name -eq 'TaskPassword') { continue }
        $Value = $script:ScriptBoundParameters[$Name]
        if ($Value -is [switch]) {
            if ($Value.IsPresent) { $Arguments.Add("-$Name") }
            continue
        }
        $Arguments.Add("-$Name")
        foreach ($Item in @($Value)) { $Arguments.Add("`"$Item`"") }
    }
    # Written out as well, because the profile may have changed or be gone by the time someone reads this.
    foreach ($Name in @($script:ProfileValues.Keys)) {
        $Value = $script:ProfileValues[$Name]
        if ($Value -is [switch]) {
            if ($Value.IsPresent) { $Arguments.Add("-$Name") }
            continue
        }
        $Arguments.Add("-$Name")
        foreach ($Item in @($Value)) { $Arguments.Add("`"$Item`"") }
    }
    return ($Arguments -join ' ')
}

# Renders the record as indented text. Deliberately generic, so a field added to the record shows up in
# the report without this having to know about it.
function Format-TattooText {
    param(
        $Value,
        [int]$Indent = 0
    )

    $Pad = ' ' * ($Indent * 2)
    $Lines = New-Object System.Collections.Generic.List[string]

    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($Key in @($Value.Keys)) {
            $Item = $Value[$Key]
            if ($Item -is [System.Collections.IDictionary]) {
                $Lines.Add("$Pad${Key}:")
                $Lines.AddRange([string[]]@(Format-TattooText -Value $Item -Indent ($Indent + 1)))
                continue
            }
            if ($Item -is [System.Array] -or $Item -is [System.Collections.IList]) {
                $Entries = @($Item)
                if ($Entries.Count -eq 0) { $Lines.Add("$Pad${Key}: (none)"); continue }
                $Lines.Add("$Pad${Key}:")
                foreach ($Entry in $Entries) {
                    if ($Entry -is [System.Collections.IDictionary]) {
                        # Indented one level deeper than the bullet so the rest of the entry lines up under it.
                        $Block = @(Format-TattooText -Value $Entry -Indent ($Indent + 2))
                        if ($Block.Count -gt 0) { $Block[0] = "$Pad  - " + $Block[0].Substring(($Indent + 2) * 2) }
                        $Lines.AddRange([string[]]$Block)
                        $Lines.Add('')
                    }
                    else { $Lines.Add("$Pad  - $Entry") }
                }
                continue
            }
            $Text = if ($null -eq $Item -or "$Item" -eq '') { '(none)' } else { "$Item" }
            $Lines.Add("$Pad${Key}: $Text")
        }
    }
    else {
        $Lines.Add("$Pad$Value")
    }

    return $Lines.ToArray()
}

# Writes the record folder into the extracted media, just before oscdimg packages it. Failing to do so
# must never cost the build, so everything in here is best-effort.
function Write-BuildTattoo {
    param(
        [Parameter(Mandatory)][string]$MediaRoot,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Info,
        [string]$FolderName = 'WISO-Build',
        [string]$ScriptSource
    )

    $Folder = Join-Path -Path $MediaRoot -ChildPath $FolderName
    try {
        if (Test-Path -LiteralPath $Folder) { Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop | Out-Null

        $Header = @(
            'Windows ISO Updater - build record'
            ('=' * 60)
            'This folder was added by Windows-ISO-Updater and is not part of the original'
            'Microsoft media. Windows Setup ignores it, and deleting it changes nothing.'
            ''
        )
        Set-Content -LiteralPath (Join-Path $Folder 'build-info.txt') -Value ($Header + @(Format-TattooText -Value $Info)) -Encoding UTF8 -ErrorAction Stop
        Set-Content -LiteralPath (Join-Path $Folder 'build-info.json') -Value (Format-Json -Json ($Info | ConvertTo-Json -Depth 8 -Compress)) -Encoding UTF8 -ErrorAction Stop

        if ($ScriptSource -and (Test-Path -LiteralPath $ScriptSource -PathType Leaf)) {
            Copy-Item -LiteralPath $ScriptSource -Destination (Join-Path $Folder (Split-Path -Leaf $ScriptSource)) -Force -ErrorAction Stop
        }

        $SizeKB = [math]::Round((Get-ChildItem -LiteralPath $Folder -File -Recurse -Force -ErrorAction SilentlyContinue |
                    Measure-Object -Property Length -Sum).Sum / 1KB, 1)
        Write-HostTimestamp "  Wrote \$FolderName to the media ($SizeKB KB): build-info.txt, build-info.json and a copy of the script." -ForegroundColor Green
        return $true
    }
    catch {
        Write-HostTimestamp "  Could not write the build record onto the media: $($_.Exception.Message). The ISO is unaffected." -ForegroundColor Yellow
        return $false
    }
}
#endregion

#region Recovery ISO
# Builds the recovery ISO from a recovery image and a folder holding the media's boot files. The media's BCD
# boots whatever sits at \sources\boot.wim, so the recovery image placed there beside those boot files is a
# complete recovery disc with no Setup screen in front of it. Returns the path of the finished ISO.
function New-RecoveryIso {
    param(
        [Parameter(Mandatory)][string]$WinReWim,
        [Parameter(Mandatory)][string]$BootSource,
        [string]$BootManagerDir,
        [int]$Build,
        [string]$Architecture
    )

    $RecoveryRoot = Join-Path -Path $RecoveryMediaDir -ChildPath 'ISO'
    if (Test-Path -LiteralPath $RecoveryRoot) { Remove-Item -LiteralPath $RecoveryRoot -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path (Join-Path $RecoveryRoot 'sources') -Force -ErrorAction Stop | Out-Null
    # Boot files only, so an answer file holding passwords never lands on media meant for handing out.
    foreach ($Name in 'boot', 'efi', 'bootmgr', 'bootmgr.efi') {
        $From = Join-Path -Path $BootSource -ChildPath $Name
        if (Test-Path -LiteralPath $From) { Copy-Item -LiteralPath $From -Destination $RecoveryRoot -Recurse -Force -ErrorAction Stop }
    }
    # Copied off read-only media, and the boot managers below have to be replaceable.
    Get-ChildItem -LiteralPath $RecoveryRoot -Recurse -Force -File | Where-Object { $_.IsReadOnly } | ForEach-Object { $_.IsReadOnly = $false }

    # Matched to the serviced recovery image, the same way a full build matches the media's to boot.wim.
    if ($BootManagerDir) {
        foreach ($File in @(Get-ChildItem -LiteralPath $RecoveryRoot -Recurse -Force -Filter 'b*.efi' -File -ErrorAction SilentlyContinue)) {
            $Source = switch -Regex ($File.Name) {
                '^(bootmgfw|bootx64|bootia32|bootaa64)\.efi$' { Join-Path -Path $BootManagerDir -ChildPath 'bootmgfw.efi' }
                '^bootmgr\.efi$' { Join-Path -Path $BootManagerDir -ChildPath 'bootmgr.efi' }
                default { $null }
            }
            if ($Source -and (Test-Path -LiteralPath $Source)) { Copy-Item -LiteralPath $Source -Destination $File.FullName -Force -ErrorAction Stop }
        }
    }

    Write-HostTimestamp '  Placing the recovery image where the media boots from (sources\boot.wim)...'
    Export-WimImage -SourceImagePath $WinReWim -SourceIndex 1 -DestinationImagePath (Join-Path $RecoveryRoot 'sources\boot.wim') -CompressionType Max -Setbootable

    $Re = Get-WinReVersion -WinReWim $WinReWim
    $WindowsTag =
        if ($script:EffectiveServer) { Get-ServerReleaseName -Build $Build }
        elseif ($Build -ge 22000) { 'Win11' }
        elseif ($Build -gt 0) { 'Win10' }
        else { 'Windows' }
    $NameParts = @($WindowsTag, 'Recovery', ($Architecture -replace '[^A-Za-z0-9]', ''))
    if ($Re) { $NameParts += "$($Re.Build).$($Re.Ubr)" }
    $RecoveryName = ((@($NameParts) + (Get-Date -Format 'yyyyMMdd-HHmm')) -join '_') + '.iso'
    $Target = if ($RecoveryIsoFile) { $RecoveryIsoFile } else { Join-Path -Path $RecoveryIsoDir -ChildPath $RecoveryName }
    # Same 32-character rule as the main label, and the architecture is the first thing to go.
    $Label = ($NameParts -join '_').ToUpperInvariant() -replace '[^A-Z0-9]', '_'
    if ($Label.Length -gt 32) { $Label = $Label -replace '_(X64|X86|ARM64|AMD64)_', '_' }
    if ($Label.Length -gt 32) { $Label = $Label.Substring(0, 32) }
    $Label = $Label.Trim('_')

    # Built locally and copied over for the same reason as the main ISO.
    $TargetIsRemote = Test-RemotePath -Path (Split-Path -Path $Target -Parent)
    $BuildTarget = $Target
    if ($TargetIsRemote) {
        New-Item -ItemType Directory -Path $IsoStageDir -Force -ErrorAction SilentlyContinue | Out-Null
        $BuildTarget = Join-Path -Path $IsoStageDir -ChildPath (Split-Path -Leaf $Target)
    }
    if (Test-Path -LiteralPath $BuildTarget) { Remove-Item -LiteralPath $BuildTarget -Force -ErrorAction SilentlyContinue }

    $BootData = Get-OscdimgBootData -MediaRoot $RecoveryRoot
    if (-not $BootData) { throw 'the media has no boot sectors, so a recovery ISO built from it would not boot' }
    $RecoveryArgs = @('-m', '-o', '-u2', '-udfver102', "-l$Label", "-bootdata:$BootData", $RecoveryRoot, $BuildTarget)
    $null = Invoke-Oscdimg -FilePath $Oscdimg -ArgumentList $RecoveryArgs -Destination $BuildTarget
    if ($TargetIsRemote) {
        Copy-LargeFile -Path $BuildTarget -Destination $Target
        Remove-Item -LiteralPath $BuildTarget -Force -ErrorAction SilentlyContinue
    }

    Write-HostTimestamp ('  Recovery ISO created ({0:N0} MB, volume label {1}).' -f ((Get-Item -LiteralPath $Target).Length / 1MB), $Label) -ForegroundColor Green
    if ($Re) { Write-HostTimestamp "  It boots the recovery environment at $($Re.Version)." }
    return $Target
}

# Keeps the newest generated recovery ISOs in a folder and deletes the rest. No stamp records them, so only
# names this script generates are candidates, and a file path the user chose is overwritten each build anyway.
# Returns how many went and how much space that freed, for -AutoClean's summary.
function Remove-StaleRecoveryIso {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [int]$KeepCount = 3,
        [string[]]$Protected
    )

    $ProtectedPaths = @(@($Protected) | Where-Object { $_ } | ForEach-Object { "$_".TrimEnd('\').ToLowerInvariant() })
    $RecoveryName = '^(Win10|Win11|Windows|WinSrv[A-Za-z0-9]*)_Recovery_[A-Za-z0-9]+(_[\d.]+)?_\d{8}-\d{4}\.iso$'
    $RecoveryIsos = @(Get-ChildItem -LiteralPath $Directory -Filter '*.iso' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $RecoveryName } |
        Sort-Object -Property LastWriteTime -Descending)
    if ($RecoveryIsos.Count -gt 0) {
        Write-HostTimestamp "  Found $($RecoveryIsos.Count) generated recovery ISO(s), keeping the newest $KeepCount."
    }

    $Removed = 0
    $FreedMB = 0
    foreach ($Item in @($RecoveryIsos | Select-Object -Skip $KeepCount | Where-Object { $ProtectedPaths -notcontains $_.FullName.ToLowerInvariant() })) {
        try {
            $SizeMB = $Item.Length / 1MB
            Remove-Item -LiteralPath $Item.FullName -Force -ErrorAction Stop
            $Removed++
            $FreedMB += $SizeMB
            Write-HostTimestamp ('  Deleted old recovery ISO: {0} ({1:N0} MB)' -f $Item.Name, $SizeMB)
        }
        catch { Write-HostTimestamp "  Could not delete '$($Item.FullName)': $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    if ($Removed -eq 0) { Write-HostTimestamp '  No old recovery ISOs to remove.' }
    return [pscustomobject]@{ Removed = $Removed; FreedMB = $FreedMB }
}
#endregion

#region Defender exclusion (-ExcludeWorkPathFromDefender)
# Real-time scanning inspects every file DISM writes into a mounted image, and an image holds hundreds of
# thousands of them, so it slows applying updates, the component store cleanup and the commit alike.
# Microsoft's guidance for servicing images is to exclude the mount folder, and -ExcludeWorkPathFromDefender
# does that, for the length of one run, for the folders under the working folder where DISM does that work.
# Downloads, Output and OutputStaging stay scanned: they hold files from the internet and the finished ISO,
# and each of those is read only once, so scanning them costs little.
#
# The exclusions are a change to the host, so they have to come off again however the run ends. PowerShell's
# own exit event does not fire for a script run with -File, so a hidden watcher process waits for this one to
# end, whether by exit, error, Ctrl+C or a closed window, and removes them then. A marker file in the working
# folder records which run added which ones, so a run cut short by a restart is cleaned up by the next run
# instead. An exclusion that was already there before the run is never touched.

function Get-DefenderExclusionMarker {
    return (Join-Path -Path $WorkRoot -ChildPath 'DefenderExclusion.json')
}

# The folders DISM mounts into and writes the media to. docs\reference.md lists them with what each is for.
function Get-DefenderExclusionFolders {
    param([Parameter(Mandatory)][string]$WorkRoot)
    return @('ISO', 'Mount', 'WinREMount', 'BuildCheck', 'WinRECache' | ForEach-Object { Join-Path -Path $WorkRoot.TrimEnd('\') -ChildPath $_ })
}

# Whether a path is on Defender's exclusion list, ignoring case and a trailing backslash.
function Test-PathInList {
    param(
        [string[]]$List,
        [Parameter(Mandatory)][string]$Path
    )
    $Want = $Path.TrimEnd('\')
    foreach ($Item in @($List)) {
        if ("$Item".TrimEnd('\') -eq $Want) { return $true }
    }
    return $false
}

# What Defender is doing on this machine: Active, Off (real-time protection is turned off), Passive (another
# antivirus is the active one, so Defender's exclusions change nothing), or Unavailable.
# Read from the WMI class Get-MpComputerStatus wraps, because loading the Defender module costs a second and
# the environment report in every run's log header asks too.
function Get-DefenderState {
    try { $Status = Get-CimInstance -Namespace 'root/Microsoft/Windows/Defender' -ClassName MSFT_MpComputerStatus -ErrorAction Stop }
    catch { return 'Unavailable' }
    if (-not $Status) { return 'Unavailable' }
    # Older Windows 10 builds do not report a running mode at all, and are always the active antivirus.
    if ($Status.AMRunningMode -and "$($Status.AMRunningMode)" -ne 'Normal') { return 'Passive' }
    if (-not $Status.RealTimeProtectionEnabled) { return 'Off' }
    return 'Active'
}

function Add-WorkPathDefenderExclusion {
    param([Parameter(Mandatory)][string]$WorkRoot)

    switch (Get-DefenderState) {
        'Unavailable' {
            Write-HostTimestamp '-ExcludeWorkPathFromDefender: Microsoft Defender is not available on this machine, so there is nothing to exclude the working folders from.' -ForegroundColor Yellow
            return
        }
        'Passive' {
            Write-HostTimestamp '-ExcludeWorkPathFromDefender: another antivirus is doing the scanning on this machine, so a Defender exclusion would change nothing. Exclude the working folders in that antivirus instead.' -ForegroundColor Yellow
            return
        }
        'Off' {
            Write-HostTimestamp '-ExcludeWorkPathFromDefender: Defender real-time protection is already off, so there is nothing to exclude.'
            return
        }
    }

    $Folders = Get-DefenderExclusionFolders -WorkRoot $WorkRoot
    $Names = ($Folders | ForEach-Object { Split-Path -Leaf $_ }) -join ', '
    try {
        $Existing = @((Get-MpPreference -ErrorAction Stop).ExclusionPath)
        # Only the folders not already on the list are added, and only those are recorded for removal.
        $ToAdd = @($Folders | Where-Object { -not (Test-PathInList -List $Existing -Path $_) })
        if ($ToAdd.Count -eq 0) {
            Write-HostTimestamp "The working folders ($Names) are already excluded from Defender scanning, so those exclusions are left as they are."
            return
        }
        # Written before the exclusions are added, so no moment exists where Defender has them and nothing
        # records that they have to come off again.
        $Marker = Get-DefenderExclusionMarker
        [ordered]@{ Paths = $ToAdd; Pid = $PID; Added = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath $Marker -Encoding UTF8 -ErrorAction Stop
        Add-MpPreference -ExclusionPath $ToAdd -ErrorAction Stop
    }
    catch {
        Remove-Item -LiteralPath (Get-DefenderExclusionMarker) -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp "Could not exclude the working folders from Defender scanning: $($_.Exception.Message). The build carries on with scanning as usual." -ForegroundColor Yellow
        return
    }

    # Exclusions managed by Group Policy or Intune can make a local one silently not apply. Where the list
    # itself is hidden from administrators it reads back as "N/A: ...", and there is no way to check.
    $After = @((Get-MpPreference -ErrorAction SilentlyContinue).ExclusionPath)
    $Missing = @($ToAdd | Where-Object { -not (Test-PathInList -List $After -Path $_) })
    if ($Missing.Count -eq $ToAdd.Count -and -not ($After | Where-Object { "$_" -like 'N/A*' })) {
        Remove-Item -LiteralPath (Get-DefenderExclusionMarker) -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp 'Defender did not take the exclusions, most likely because its exclusions are managed by policy on this machine. The build carries on with scanning as usual.' -ForegroundColor Yellow
        return
    }

    $script:DefenderExclusionPaths = $ToAdd
    Start-DefenderExclusionWatcher
    Write-HostTimestamp "Excluded the folders DISM works in from Defender real-time scanning for this run: $Names (in $($WorkRoot.TrimEnd('\')))" -ForegroundColor Yellow
    Write-HostTimestamp '  The exclusions come off again when the run ends, however it ends. Downloads and the finished ISO are still scanned.'
}

# A hidden process that outlives this one by a moment: it waits for this process to end, then removes the
# exclusions if the marker still says this run added them. A later run that has since taken the working folder
# over rewrites the marker with its own process ID, so its exclusions are never removed from under it.
function Start-DefenderExclusionWatcher {
    $Marker = (Get-DefenderExclusionMarker) -replace "'", "''"
    $Code = @"
`$ErrorActionPreference = 'SilentlyContinue'
Wait-Process -Id $PID
`$Record = Get-Content -LiteralPath '$Marker' -Raw | ConvertFrom-Json
if (`$Record -and [int]`$Record.Pid -eq $PID) {
    # The marker goes only once the exclusions have, so a removal that failed is retried by the next run.
    try {
        Remove-MpPreference -ExclusionPath @(`$Record.Paths) -ErrorAction Stop
        Remove-Item -LiteralPath '$Marker' -Force
    }
    catch { }
}
"@
    try {
        $Shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $Encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Code))
        Start-Process -FilePath $Shell -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $Encoded" -WindowStyle Hidden -ErrorAction Stop | Out-Null
    }
    catch {
        # Not fatal: the normal end of the run removes them, and the next run clears a marker left behind.
        Write-HostTimestamp "  Could not start the process that removes the exclusions if this run is cut short: $($_.Exception.Message)"
    }
}

# Called as the run finishes, so the exclusions are gone before the window waits for Enter.
function Remove-WorkPathDefenderExclusion {
    if (-not $script:DefenderExclusionPaths) { return }
    try {
        Remove-MpPreference -ExclusionPath $script:DefenderExclusionPaths -ErrorAction Stop
        Remove-Item -LiteralPath (Get-DefenderExclusionMarker) -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp "Removed the Defender exclusions for the working folders: $(($script:DefenderExclusionPaths | ForEach-Object { Split-Path -Leaf $_ }) -join ', ')"
        $script:DefenderExclusionPaths = $null
    }
    catch {
        # The watcher tries again once the process ends, and the next run after that.
        Write-HostTimestamp "Could not remove the Defender exclusions yet ($($_.Exception.Message)). They are removed when this window closes." -ForegroundColor Yellow
    }
}

# A marker found at startup belongs to a run that never got to remove its exclusions, because a restart or
# power cut took the watcher down with it. This run holds the working folder's lock, so that run is over.
function Clear-StaleDefenderExclusion {
    $Marker = Get-DefenderExclusionMarker
    if (-not (Test-Path -LiteralPath $Marker -PathType Leaf)) { return }
    try {
        $Record = Get-Content -LiteralPath $Marker -Raw -ErrorAction Stop | ConvertFrom-Json
        $Paths = @($Record.Paths | Where-Object { $_ })
        if ($Paths.Count -gt 0 -and (Get-Command -Name Remove-MpPreference -ErrorAction SilentlyContinue)) {
            Remove-MpPreference -ExclusionPath $Paths -ErrorAction Stop
            Write-HostTimestamp "Removed the Defender exclusions an interrupted run left behind: $($Paths -join ', ')"
            Write-Host $LineBreak
        }
        Remove-Item -LiteralPath $Marker -Force -ErrorAction SilentlyContinue
    }
    catch {
        Write-HostTimestamp "Could not remove the Defender exclusions an interrupted run left behind: $($_.Exception.Message). Remove them in Windows Security if they are still listed." -ForegroundColor Yellow
    }
}
#endregion

#region Environment report
# What the log header records about the machine, so a log attached to an issue already answers the questions
# that otherwise take a round of replies: which Windows and DISM did the servicing, what was scanning the
# files, whether the host was waiting on a restart, what the working drive is, and how the downloads reached
# the internet. Every detail is read on its own and turns into "unknown" rather than stopping the run, because
# none of it is worth failing a build over. Nothing that identifies the hardware itself, such as a serial
# number, is read.

# The proxy set with "netsh winhttp set proxy", read from its registry blob rather than from netsh, whose
# output is translated. The blob is a version, a counter, a flags word, then a length-prefixed ASCII string.
function Get-WinHttpProxy {
    param([byte[]]$Settings)
    if (-not $Settings -or $Settings.Length -lt 16) { return $null }
    $Length = [System.BitConverter]::ToInt32($Settings, 12)
    if ($Length -le 0 -or 16 + $Length -gt $Settings.Length) { return $null }
    return [System.Text.Encoding]::ASCII.GetString($Settings, 16, $Length)
}

# Whether the manufacturer and model a machine reports are a hypervisor's. "Hypervisor present" alone cannot
# say, because it is also true on a physical host that has Hyper-V or virtualization-based security turned on.
function Test-VirtualMachineModel {
    param(
        [string]$Manufacturer,
        [string]$Model
    )
    $Text = "$Manufacturer $Model"
    return ($Text -match '(?i)virtual machine|vmware|virtualbox|innotek|qemu|kvm|xen|parallels|bochs|amazon ec2|google compute engine')
}

# How long ago, in the two largest units that matter: "3 days 4 hours", "5 hours 12 minutes", "12 minutes".
function Format-Uptime {
    param([TimeSpan]$Uptime)
    $Part = { param($Count, $Unit) if ($Count -eq 1) { "1 $Unit" } else { "$Count ${Unit}s" } }
    if ($Uptime.TotalDays -ge 1) { return '{0} {1}' -f (& $Part ([int][math]::Floor($Uptime.TotalDays)) 'day'), (& $Part $Uptime.Hours 'hour') }
    if ($Uptime.TotalHours -ge 1) { return '{0} {1}' -f (& $Part $Uptime.Hours 'hour'), (& $Part $Uptime.Minutes 'minute') }
    return (& $Part ([int][math]::Max(0, [math]::Floor($Uptime.TotalMinutes))) 'minute')
}

function Format-Gigabytes {
    param([double]$Bytes)
    if ($Bytes -ge 100GB) { return ('{0:N0} GB' -f ($Bytes / 1GB)) }
    return ('{0:N1} GB' -f ($Bytes / 1GB))
}

# Returns the lines of the report as label, value and colour. Yellow marks the one thing worth fixing before
# a build: a restart the host's own servicing stack is waiting on.
function Get-EnvironmentReport {
    param([Parameter(Mandatory)][string]$WorkRoot)

    $Lines = [System.Collections.Generic.List[psobject]]::new()
    $Add = { param($Label, $Value, $Color = 'Gray') $Lines.Add([pscustomobject]@{ Label = $Label; Value = $Value; Color = $Color }) }
    $Os = $null
    try { $Os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch { }

    # Windows, with the patch level (UBR) the CIM caption leaves out.
    try {
        $Current = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $Name = ("$($Os.Caption)" -replace '^Microsoft\s+', '').Trim()
        $Release = if ($Current.DisplayVersion) { " $($Current.DisplayVersion)" } elseif ($Current.ReleaseId) { " $($Current.ReleaseId)" } else { '' }
        & $Add 'Windows' ('{0}{1}, build {2}.{3}, {4}' -f $Name, $Release, $Current.CurrentBuildNumber, $Current.UBR, $Os.OSArchitecture)
    }
    catch { & $Add 'Windows' 'unknown' }

    & $Add 'PowerShell' ('{0} ({1}), host: {2}' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, $Host.Name)

    # The DISM that services the image is the host's own. One older than the image it services is a common
    # reason an update refuses to apply.
    try {
        $Dism = Get-Command -Name 'dism.exe' -CommandType Application -ErrorAction Stop | Select-Object -First 1
        & $Add 'DISM' ('{0} ({1})' -f $Dism.FileVersionInfo.ProductVersion, $Dism.Source)
    }
    catch { & $Add 'DISM' 'unknown' }

    # Who the run is, and whether BITS can work for that logon (see Test-BitsUsable).
    try {
        $Identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $Elevated = ([System.Security.Principal.WindowsPrincipal]$Identity).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
        $Session = if ($Scheduled) { 'scheduled run' } elseif ([Environment]::UserInteractive) { 'interactive' } else { 'non-interactive' }
        $Bits = if (Test-BitsUsable) { 'BITS available' } else { 'BITS not available for this logon' }
        & $Add 'Run as' ('{0}, {1}, {2}, {3}' -f $Identity.Name, $(if ($Elevated) { 'elevated' } else { 'not elevated' }), $Session, $Bits)
    }
    catch { & $Add 'Run as' 'unknown' }

    # What scans the files DISM writes. Security Center lists third-party products on client Windows only,
    # so on Server just Defender's own state is known.
    try {
        $Products = @()
        try {
            $Products = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
                    ForEach-Object { $_.displayName } | Where-Object { $_ -and $_ -notmatch '(?i)^Windows Defender$|^Microsoft Defender' } | Select-Object -Unique)
        }
        catch { }
        $Defender = switch (Get-DefenderState) {
            'Active' { 'Microsoft Defender, real-time protection on' }
            'Off' { 'Microsoft Defender, real-time protection off' }
            'Passive' { 'Microsoft Defender in passive mode' }
            default { 'Microsoft Defender not available' }
        }
        & $Add 'Antivirus' ($(if ($Products) { "$($Products -join ', '); " }) + $Defender)
    }
    catch { & $Add 'Antivirus' 'unknown' }

    # A pending restart from the host's own servicing stack can make DISM refuse to service an offline image.
    # Pending file renames are reported too, but most installers leave those behind, so they are not a warning.
    try {
        $Cbs = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        $Wu = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        $Renames = [bool](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue)
        if ($Cbs -or $Wu) {
            $Why = @(if ($Cbs) { 'servicing stack' }; if ($Wu) { 'Windows Update' }) -join ' and '
            & $Add 'Restart pending' "yes, for the $Why. Restart before building if DISM fails to apply an update." 'Yellow'
        }
        elseif ($Renames) { & $Add 'Restart pending' 'no, though some files are waiting to be replaced at the next restart' }
        else { & $Add 'Restart pending' 'no' }
    }
    catch { & $Add 'Restart pending' 'unknown' }

    # A machine up for weeks has had longer for servicing and updates to queue work behind a restart.
    try {
        if (-not $Os -or -not $Os.LastBootUpTime) { throw 'no boot time' }
        $Boot = [datetime]$Os.LastBootUpTime
        & $Add 'Last restart' ('{0} at {1} ({2} ago)' -f (Get-FriendlyDate -Date $Boot), $Boot.ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture), (Format-Uptime -Uptime ((Get-Date) - $Boot)))
    }
    catch { & $Add 'Last restart' 'unknown' }

    # The working drive decides most of a build's speed (see docs\usage.md, Speeding Up a Build). The disk
    # behind it is read from the Storage WMI classes, because the Storage module's own commands take most of a
    # second just to load.
    try {
        $Letter = (Split-Path -Path $WorkRoot -Qualifier).TrimEnd(':')
        $Volume = [System.IO.DriveInfo]::new($Letter)
        $Drive = '{0}: {1}, {2} free of {3}' -f $Letter, $Volume.DriveFormat, (Format-Gigabytes $Volume.AvailableFreeSpace), (Format-Gigabytes $Volume.TotalSize)
        try {
            $Storage = 'root/Microsoft/Windows/Storage'
            $DiskNumber = (Get-CimInstance -Namespace $Storage -ClassName MSFT_Partition -Filter "DriveLetter='$Letter'" -ErrorAction Stop | Select-Object -First 1).DiskNumber
            $Physical = Get-CimInstance -Namespace $Storage -ClassName MSFT_PhysicalDisk -ErrorAction Stop | Where-Object { "$($_.DeviceId)" -eq "$DiskNumber" } | Select-Object -First 1
            if ($Physical) {
                $Bus = switch ([int]$Physical.BusType) { 1 { 'SCSI' } 3 { 'ATA' } 7 { 'USB' } 8 { 'RAID' } 9 { 'iSCSI' } 10 { 'SAS' } 11 { 'SATA' } 12 { 'SD card' } 14 { 'virtual' } 15 { 'virtual' } 16 { 'Storage Spaces' } 17 { 'NVMe' } default { '' } }
                $Media = switch ([int]$Physical.MediaType) { 3 { 'HDD' } 4 { 'SSD' } 5 { 'SCM' } default { 'disk' } }
                $Drive += ", on $("$Bus $Media".Trim()) ($("$($Physical.FriendlyName)".Trim()))"
            }
        }
        catch { }
        & $Add 'Working drive' $Drive
    }
    catch { & $Add 'Working drive' 'unknown' }

    # BITS follows the user's proxy settings, and Invoke-WebRequest the same, while the WinHTTP proxy covers
    # services. Either one can be the reason a download fails.
    try {
        $Target = [uri]'https://catalog.update.microsoft.com'
        $UserProxy = [System.Net.WebRequest]::GetSystemWebProxy().GetProxy($Target)
        $Parts = @()
        if ($UserProxy -and $UserProxy.Host -ne $Target.Host) { $Parts += "user $($UserProxy.GetLeftPart([System.UriPartial]::Authority))" }
        $WinHttp = Get-WinHttpProxy -Settings (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -Name WinHttpSettings -ErrorAction SilentlyContinue).WinHttpSettings
        if ($WinHttp) { $Parts += "WinHTTP $WinHttp" }
        & $Add 'Proxy' $(if ($Parts) { $Parts -join '; ' } else { 'none, direct connection' })
    }
    catch { & $Add 'Proxy' 'unknown' }

    # Explains a slow run. The model is the marketing name, never a serial number. The processor name comes
    # from the registry because Win32_Processor takes over a second, and that cost is also why only threads
    # are shown: the physical core count is only in Win32_Processor.
    try {
        $System = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $Machine = "$("$($System.Manufacturer)".Trim()) $("$($System.Model)".Trim())".Trim()
        if (Test-VirtualMachineModel -Manufacturer $System.Manufacturer -Model $System.Model) { $Machine += ' (virtual machine)' }
        $CpuName = "$((Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction SilentlyContinue).ProcessorNameString)" -replace '\s+', ' '
        if (-not $CpuName.Trim()) { $CpuName = 'processor unknown' }
        $Memory = if ($Os) { '{0} memory, {1} free' -f (Format-Gigabytes ([double]$Os.TotalVisibleMemorySize * 1KB)), (Format-Gigabytes ([double]$Os.FreePhysicalMemory * 1KB)) } else { 'memory unknown' }
        & $Add 'Hardware' ('{0}; {1}, {2} threads; {3}' -f $Machine, $CpuName.Trim(), [Environment]::ProcessorCount, $Memory)
    }
    catch { & $Add 'Hardware' 'unknown' }

    return $Lines
}
#endregion
#endregion

#region Version check
# Each run asks GitHub for the latest release, so an old copy of the script says so. The check must never slow a
# build or stop one. The request starts before the run header and is collected after the environment report,
# which takes about as long, and the whole check gives up after a few seconds. A check that cannot reach GitHub
# is written only to the .log, so an offline or locked-down machine sees nothing about it on the console.
# -SkipVersionCheck turns it off.
$script:VersionCheckUrl = 'https://api.github.com/repos/bryceforsm/Windows-ISO-Updater/releases/latest'
$script:LatestReleaseUrl = 'https://github.com/bryceforsm/Windows-ISO-Updater/releases/latest'

# Sends the request and returns at once, without waiting for the answer. Returns an object holding the pending
# request, or one holding the error when the request could not even be sent.
function Start-VersionCheck {
    param(
        [string]$Url = $script:VersionCheckUrl,
        [int]$TimeoutSeconds = 3
    )
    try {
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        # Windows PowerShell 5.1 can still default to TLS 1.0, which GitHub refuses.
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $Client = New-Object System.Net.Http.HttpClient
        $Client.Timeout = [timespan]::FromSeconds($TimeoutSeconds)
        # GitHub's API refuses a request with no User-Agent. This one names only the script and its version.
        $Client.DefaultRequestHeaders.UserAgent.ParseAdd("Windows-ISO-Updater/$ScriptVersion")
        $Client.DefaultRequestHeaders.Accept.ParseAdd('application/vnd.github+json')
        return [pscustomobject]@{
            Client   = $Client
            Task     = $Client.GetStringAsync($Url)
            Deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
            Error    = $null
        }
    }
    catch {
        return [pscustomobject]@{ Client = $null; Task = $null; Deadline = [datetime]::UtcNow; Error = $_.Exception.Message }
    }
}

# Compares this script's version with a release tag. Both are yyyy.MM.dd.<revision>, which [version] orders
# correctly. Status is Latest, Outdated, Newer (a build from main that has not been released yet) or Failed.
function Compare-ScriptVersion {
    param(
        [string]$Current,
        [string]$Latest,
        [string]$Url = $script:LatestReleaseUrl
    )
    $Tag = "$Latest".Trim() -replace '^[vV]', ''
    $CurrentVersion = $null
    $LatestVersion = $null
    if (-not [version]::TryParse("$Current", [ref]$CurrentVersion)) {
        return [pscustomobject]@{ Status = 'Failed'; Latest = $Tag; Url = $Url; Reason = "this script's version '$Current' is not a version number" }
    }
    if (-not [version]::TryParse($Tag, [ref]$LatestVersion)) {
        return [pscustomobject]@{ Status = 'Failed'; Latest = $Tag; Url = $Url; Reason = "the latest release's tag '$Latest' is not a version number" }
    }
    $Status =
        if ($CurrentVersion -lt $LatestVersion) { 'Outdated' }
        elseif ($CurrentVersion -gt $LatestVersion) { 'Newer' }
        else { 'Latest' }
    return [pscustomobject]@{ Status = $Status; Latest = $Tag; Url = $Url; Reason = $null }
}

# Waits for the answer until the check's deadline at most, then compares it with this script's version. Never
# throws: anything that goes wrong comes back as Status Failed with the reason.
function Receive-VersionCheck {
    param(
        [Parameter(Mandatory)]$Check,
        [string]$Current = $ScriptVersion
    )
    $Failed = { param($Reason) [pscustomobject]@{ Status = 'Failed'; Latest = $null; Url = $script:LatestReleaseUrl; Reason = $Reason } }
    try {
        if ($Check.Error) { return & $Failed $Check.Error }
        $Wait = [int][math]::Max(0, ($Check.Deadline - [datetime]::UtcNow).TotalMilliseconds)
        if (-not $Check.Task.Wait($Wait)) {
            if ($Check.Client) { $Check.Client.CancelPendingRequests() }
            return & $Failed 'GitHub did not answer in time'
        }
        $Release = $Check.Task.Result | ConvertFrom-Json
        $Url = if ($Release.html_url) { "$($Release.html_url)" } else { $script:LatestReleaseUrl }
        return Compare-ScriptVersion -Current $Current -Latest "$($Release.tag_name)" -Url $Url
    }
    catch {
        # A failed request surfaces as an AggregateException, whose innermost error is the one worth logging.
        return & $Failed $_.Exception.GetBaseException().Message
    }
    finally {
        if ($Check.Client) { $Check.Client.Dispose() }
    }
}

# Shows the result. A check that failed or was skipped goes only to the .log.
function Write-VersionCheckResult {
    param(
        [Parameter(Mandatory)]$Result,
        [string]$Current = $ScriptVersion
    )
    switch ($Result.Status) {
        'Latest' {
            Write-HostTimestamp ('{0,-15}: v{1} is the latest release' -f 'Version check', $Current) -ForegroundColor Green
        }
        'Outdated' {
            Write-HostTimestamp ('{0,-15}: v{1} is available, and this is v{2}. Download it from {3}' -f 'Version check', $Result.Latest, $Current, $Result.Url) -ForegroundColor Yellow
        }
        'Newer' {
            Write-HostTimestamp ('{0,-15}: v{1} is newer than the latest release, v{2}' -f 'Version check', $Current, $Result.Latest)
        }
        'Skipped' {
            Write-CMTraceLog -Message 'Version check: skipped (-SkipVersionCheck).'
        }
        default {
            Write-CMTraceLog -Message "Version check: could not find out whether v$Current is the latest release ($($Result.Reason)). See $($script:LatestReleaseUrl)."
        }
    }
}
#endregion
#region Run header
# A step that throws ends the run with PowerShell's own error. This finishes with the console first (taskbar,
# title, bell), then lets the error through unchanged. A trap covers the whole script wherever it is written, so
# it checks that the function exists, for an error raised before the functions are defined.
trap {
    if (Get-Command -Name Complete-ConsoleRun -CommandType Function -ErrorAction SilentlyContinue) { Complete-ConsoleRun -Failed }
    break
}

# Started now and collected after the environment report, so waiting for GitHub overlaps work the run does anyway.
$VersionCheck = if (-not $SkipVersionCheck) { Start-VersionCheck }
Write-Host $LineBreak
Write-HostTimestamp "Windows ISO Updater v$ScriptVersion (slipstream latest updates into a new ISO) on $($env:ComputerName)" -ForegroundColor Cyan
Write-HostTimestamp "Run date       : $(Get-FriendlyDate)"
if ($ConfigPath) {
    Write-HostTimestamp "Profile        : $ConfigPath"
    Write-HostTimestamp "  Settings applied from it: $(if ($script:ProfileValues.Count -gt 0) { @($script:ProfileValues.Keys) -join ', ' } else { 'none' })"
}
# Recorded because culture-sensitive parsing (e.g. the catalog's "Last Updated" column) breaks only on
# non-en-US machines, so the log needs to say what locale actually ran without asking the reporter to check.
# Script-scoped so the build tattoo, written much later, can reuse this instead of reading it a second time.
$script:CurrentCulture   = [System.Globalization.CultureInfo]::CurrentCulture
$script:CurrentUICulture = [System.Globalization.CultureInfo]::CurrentUICulture
$script:SystemLocale     = try { (Get-WinSystemLocale -ErrorAction Stop).Name } catch { 'unknown' }
Write-HostTimestamp "Locale         : Thread culture $($script:CurrentCulture.Name), UI culture $($script:CurrentUICulture.Name), system locale $script:SystemLocale"
# The machine this run is on, so a log attached to an issue already says (see Get-EnvironmentReport).
foreach ($EnvLine in (Get-EnvironmentReport -WorkRoot $WorkRoot)) {
    $EnvText = '{0,-15}: {1}' -f $EnvLine.Label, $EnvLine.Value
    if ($EnvLine.Color -eq 'Gray') { Write-HostTimestamp $EnvText }
    else { Write-HostTimestamp $EnvText -ForegroundColor $EnvLine.Color }
}
$VersionCheckResult = if ($VersionCheck) { Receive-VersionCheck -Check $VersionCheck } else { [pscustomobject]@{ Status = 'Skipped' } }
Write-VersionCheckResult -Result $VersionCheckResult
if ($ServiceWinRE) {
    Write-HostTimestamp '-ServiceWinRE is deprecated and does nothing. The recovery image is serviced by default now, so pass -SkipWinRE to turn it off.' -ForegroundColor Yellow
}
if ($Server) {
    Write-HostTimestamp '-Server is deprecated and no longer needed. Server media is detected from the image itself, so -IsoPath pointed at a Server ISO (or one dropped into the download folder) is enough.' -ForegroundColor Yellow
}
if ($RecoveryIsoOnly) {
    if ($CheckOnly) {
        Write-HostTimestamp '-CheckOnly cannot be combined with -RecoveryIsoOnly, which keeps no build stamps to compare against.' -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $RecoveryIgnored = @('Edition', 'KeepEditions', 'KeepAllEditions', 'UpdatePath', 'SkipDotNet', 'SkipSetupDU', 'BaselineOnly',
        'VerifyPatchLevel', 'CompressEsd', 'FastCompression', 'ExcludeWorkPathFromDefender', 'UnattendPath', 'DriverPath', 'AllowUnsignedDrivers', 'ExtraFilesPath',
        'SkipTattoo', 'AnonymousTattoo', 'StripImageResidue', 'VolumeLabel', 'IsoNamePrefix', 'IsoNameSuffix', 'Force', 'NoStamp', 'StampPath') |
        Where-Object { $script:ScriptBoundParameters.ContainsKey($_) -or $script:ProfileValues.Contains($_) }
    if ($RecoveryIgnored) {
        Write-HostTimestamp "-RecoveryIsoOnly builds only the recovery ISO, so these are ignored: $((@($RecoveryIgnored) | ForEach-Object { "-$_" }) -join ', ')" -ForegroundColor Yellow
    }
}
# Raised before the log existed, so the console already showed it and only the .log still needs it.
if ($script:LogDirProblem) { Write-CMTraceLog -Message $script:LogDirProblem -Type 2 }
# With -Server gone, the last build here is the only thing that knows this is Server media before an ISO
# has been found, which is what keeps a scheduled Server run from downloading client media by mistake.
if (-not $script:EffectiveServer -and -not $NoStamp) {
    $LastStamp = Get-PreviousBuildStamp
    if ($LastStamp -and $LastStamp.Image) { $script:EffectiveServer = [bool]$LastStamp.Image.Server }
}
Write-Host $LineBreak

#endregion

#region Scheduled task registration (-RegisterScheduledTask / -UnregisterScheduledTask)
# Both of these only touch Task Scheduler and then exit, with nothing downloaded or built.
if ($UnregisterScheduledTask) {
    try {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
            Write-HostTimestamp "Scheduled task '$TaskName' removed." -ForegroundColor Green
        }
        else {
            Write-HostTimestamp "No scheduled task named '$TaskName' exists." -ForegroundColor Yellow
        }
    }
    catch {
        Write-HostTimestamp "Could not remove the scheduled task '$TaskName': $($_.Exception.Message)" -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    Stop-RunLogging | Out-Null
    exit 0
}

if ($RegisterScheduledTask) {
    try {
        Register-UpdaterScheduledTask
    }
    catch {
        Write-HostTimestamp "Could not register the scheduled task: $($_.Exception.Message)" -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    Write-Host $LineBreak
    Stop-RunLogging | Out-Null
    exit 0
}

$WinInfo = Get-InstalledWindowsInfo

# Warn if a working/download/log path looks like a cloud-synced folder - servicing from there is unreliable.
$CloudPattern = '(?i)[\\/](My Drive|Google Drive|GoogleDrive|OneDrive|OneDrive - |Dropbox|iCloudDrive|Box)[\\/]'
foreach ($Pair in @(@{ Name = 'Working folder'; Path = $WorkRoot }, @{ Name = 'Download folder'; Path = $DlDir }, @{ Name = 'Log folder'; Path = $LogDir })) {
    if ($Pair.Path -match $CloudPattern -or $Pair.Path -match '(?i)OneDrive') {
        Write-HostTimestamp "WARNING: The $($Pair.Name.ToLower()) is on a cloud-synced path ($($Pair.Path))." -ForegroundColor Yellow
        Write-HostTimestamp "  DISM cannot reliably service files that a cloud client streams/dehydrates. Use -WorkPath and -DownloadPath to point at a LOCAL disk (e.g. C:\WISO-Work)." -ForegroundColor Yellow
    }
}

foreach ($Dir in @($WorkRoot, $DlDir)) {
    try {
        if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force -ErrorAction Stop | Out-Null }
    }
    catch {
        Write-HostTimestamp "Could not create the folder '$Dir': $($_.Exception.Message). Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
}

# These two lines describe the download request, so they are misleading once a local ISO exists: it
# decides the architecture and release, not the host or the parameters.
$LocalIsoAvailable = if ($IsoPath) {
    [bool]((Test-Path -LiteralPath $IsoPath -PathType Leaf) -or
        ((Test-Path -LiteralPath $IsoPath -PathType Container) -and (Find-SourceIso -Directory $IsoPath -Largest:$UseLargestIso)))
}
else {
    [bool](Find-SourceIso -Directory $DlDir -Largest:$UseLargestIso)
}
if (-not $LocalIsoAvailable) {
    Write-HostTimestamp "Architecture   : $($WinInfo.Architecture)"
    if ($script:EffectiveServer) { Write-HostTimestamp 'Target         : Windows Server (whatever release the ISO you supply contains)' }
    else { Write-HostTimestamp "Target         : Windows $WindowsVersion ($Release, $Language)" }
    Write-Host $LineBreak
}
Write-HostLog 'Everything this run writes goes under the working folder:' -ForegroundColor Cyan
Write-HostLog "  Working folder   : $WorkRoot"
Write-HostLog "    Extracted media: $ExtractDir"
Write-HostLog "    DISM mount     : $MountDir"
Write-HostLog "  Downloads        : $DlDir"
if (-not $IsoPath) { Write-HostLog '                     (drop your own .iso here and it is used instead of downloading one)' }
Write-HostLog "  Logs             : $LogDir"
if (-not $NoStamp) { Write-HostLog "  Build stamps     : $StampRoot" }
# Nothing has read the image yet, so only the parts settled before then are filled in. Only a client download
# knows its release in advance; a local ISO or Server media is named after whatever the image turns out to be.
$IsoNameRelease = if (-not $LocalIsoAvailable -and -not $script:EffectiveServer) { "Win$WindowsVersion" } else { '<release>' }
$IsoNameBase = "$($IsoNameRelease)_<edition>_<arch>_<language>_<build>.<UBR>_<date-time>"
$IsoNameExample = "$IsoNamePrefix$IsoNameBase$IsoNameSuffix.iso"
Write-HostLog "  Finished ISO     : $(if ($OutputIsoPath) { $OutputIsoPath } else { Join-Path $FinishedIsoDir $IsoNameExample })"
Write-Host ''
Write-HostLog '  Nothing outside these folders is changed. -WorkPath moves all of it, and -DownloadPath, -LogPath'
Write-HostLog '  and -OutputIsoPath override the individual folders.'
Write-Host $LineBreak

#endregion

#region One run at a time per work folder
# Everything past this point assumes it owns the mount directories, so a second run sharing a work folder
# would discard the first one's live mount as if it were stale. Keyed on the work folder, so runs pointed
# at different -WorkPath folders are still free to go side by side. The mutex is never released explicitly:
# Windows drops it when the process ends, and a waiter that inherits an abandoned one is the owner anyway.
$WorkKeyBytes = [System.Security.Cryptography.SHA256]::Create().ComputeHash(
    [System.Text.Encoding]::Unicode.GetBytes($WorkRoot.TrimEnd('\').ToLowerInvariant()))
$WorkKey = ([System.BitConverter]::ToString($WorkKeyBytes) -replace '-', '').Substring(0, 16)
$script:RunMutex = New-Object System.Threading.Mutex($false, "Global\WindowsIsoUpdater_$WorkKey")
$HaveRunMutex = $false
try { $HaveRunMutex = $script:RunMutex.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] { $HaveRunMutex = $true }
if (-not $HaveRunMutex) {
    Write-HostTimestamp "Another Windows-ISO-Updater run is already using $WorkRoot." -ForegroundColor Red
    Write-HostTimestamp '  Wait for it to finish, or start this one with a different -WorkPath so the two do not share a mount folder.' -ForegroundColor Red
    Stop-RunLogging | Out-Null
    exit 1
}

#endregion

#region Clean up leftovers from an interrupted run
# Runs whether or not this run asks for an exclusion, because a stale one should not outlive the run that made it.
Clear-StaleDefenderExclusion

# Add-UpdateGroup stages each package in its own pkgstage_* folder, the serviced recovery image waits in
# WinRECache, -RecoveryIsoPath assembles its media in RecoveryMedia, and a servicing stack pulled out of an
# update waits in ServicingStack (or ssucheck_* while a package is being identified). All are deleted when the step that
# made them finishes, but a run that was killed outright never reaches that and leaves several GB behind.
# Cleared before the free space check so the reading reflects what is really available.
$StaleStages = @(Get-ChildItem -LiteralPath $WorkRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'pkgstage_*' -or $_.Name -like 'ssucheck_*' -or $_.Name -in 'WinRECache', 'RecoveryMedia', 'ServicingStack' })
if ($StaleStages.Count -gt 0) {
    $StageFreedMB = 0
    $StageRemoved = 0
    foreach ($Stale in $StaleStages) {
        try {
            $StageSizeMB = (Get-ChildItem -LiteralPath $Stale.FullName -File -Recurse -ErrorAction SilentlyContinue |
                    Measure-Object -Property Length -Sum).Sum / 1MB
            Remove-Item -LiteralPath $Stale.FullName -Recurse -Force -ErrorAction Stop
            $StageRemoved++
            $StageFreedMB += $StageSizeMB
        }
        catch {
            Write-HostTimestamp "  Could not remove the leftover staging folder '$($Stale.Name)': $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    if ($StageRemoved -gt 0) {
        Write-HostTimestamp ('Removed {0} staging folder(s) left behind by an interrupted run, freeing {1:N0} MB.' -f $StageRemoved, $StageFreedMB)
        Write-Host $LineBreak
    }
}

# An ISO staged for a network destination is deleted the moment it has been copied, so anything still here
# belongs to a run that died in between, or to a copy that failed and has since been dealt with by hand.
foreach ($StaleIso in @(Get-ChildItem -LiteralPath $IsoStageDir -Filter '*.iso' -File -ErrorAction SilentlyContinue)) {
    try {
        $StaleSizeMB = $StaleIso.Length / 1MB
        Remove-Item -LiteralPath $StaleIso.FullName -Force -ErrorAction Stop
        Write-HostTimestamp ('Removed a staged ISO left behind by an interrupted run: {0} ({1:N0} MB).' -f $StaleIso.Name, $StaleSizeMB)
        Write-Host $LineBreak
    }
    catch {
        Write-HostTimestamp "  Could not remove the staged ISO '$($StaleIso.Name)': $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# A run killed while an image was mounted leaves the mount folders full of files owned by TrustedInstaller,
# and DISM will not mount into a directory that is not empty. Released here rather than at first use so the
# problem surfaces in seconds instead of after the download and extraction have already run.
$MountsCleared = $false
foreach ($StaleName in @('Mount', 'WinREMount', 'BuildCheck')) {
    $StalePath = Join-Path -Path $WorkRoot -ChildPath $StaleName
    if (-not (Test-Path -LiteralPath $StalePath)) { continue }

    if (-not (Get-ChildItem -LiteralPath $StalePath -Force -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $StalePath -Force -ErrorAction SilentlyContinue
        continue
    }

    Write-HostTimestamp "A previous run left files behind in $StalePath, clearing them..." -ForegroundColor Yellow
    try {
        # Releases any mount DISM still tracks there first, because deleting a tracked mount folder orphans it.
        Reset-MountDirectory -Path $StalePath
        Remove-Item -LiteralPath $StalePath -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp '  Cleared.' -ForegroundColor Green
        $MountsCleared = $true
    }
    catch {
        Write-HostTimestamp "  $($_.Exception.Message)" -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
}
if ($MountsCleared) { Write-Host $LineBreak }

#endregion

#region Disk space check
# DISM mounts and services images inside the working folder, which a network share cannot support.
if (Test-RemotePath -Path $WorkRoot) {
    Write-HostTimestamp "The working folder is not on a local disk: $WorkRoot" -ForegroundColor Red
    Write-HostTimestamp '  A UNC path, a mapped network drive, or a drive letter that does not exist in this session cannot be used to mount and service images. Point -WorkPath at a local drive with plenty of free space.' -ForegroundColor Red
    Stop-RunLogging | Out-Null
    exit 1
}

# The download (~8 GB), extracted media (~8 GB), the mounted image, and the re-exported image all coexist
# during the build, so the working drive needs plenty of headroom.
$FreeGB = Get-DriveFreeGB -Path $WorkRoot
if ($null -eq $FreeGB) {
    Write-HostTimestamp 'Could not determine free disk space on the working drive. Continuing with caution.' -ForegroundColor Yellow
}
else {
    Write-HostTimestamp "Free space on the working drive: $FreeGB GB"
    # A recovery-only run stages at most one edition converted out of an install.esd.
    $RequiredGB = if ($RecoveryIsoOnly) { 10 } else { 50 }
    if ($FreeGB -lt $RequiredGB) {
        if ($CheckOnly) {
            # -CheckOnly builds nothing, so it only needs to say that a build would not fit right now.
            Write-HostTimestamp "Less than $RequiredGB GB is free on the working drive, so a build could not run here as things stand." -ForegroundColor Yellow
        }
        else {
            Write-HostTimestamp "CRITICAL: Less than $RequiredGB GB free on the working drive. Building a patched ISO needs a lot of scratch space. Free up space, choose another drive with -WorkPath, and try again." -ForegroundColor Red
            Stop-RunLogging | Out-Null
            exit 1
        }
    }
}
Write-Host $LineBreak

#endregion

#region Validate the output ISO location
# The rest of the build takes hours and oscdimg is the last thing it runs, so a missing folder, a share
# that is not writable, or an ISO still mounted from a previous run has to be caught here instead.
$OutputIsRemote = $false
if (-not $ListEditions -and -not $CheckOnly -and -not $RecoveryIsoOnly) {
    $OutputDir = if ($OutputIsoPath) { Split-Path -Path $OutputIsoPath -Parent } else { $FinishedIsoDir }
    $OutputProblem = Get-OutputPathProblem -Directory $OutputDir -FilePath $OutputIsoPath
    if ($OutputProblem) {
        Write-HostTimestamp 'The finished ISO could not be written where it is meant to go.' -ForegroundColor Red
        Write-HostTimestamp "  $OutputProblem" -ForegroundColor Red
        Write-HostTimestamp '  Fix the destination or point -OutputIsoPath somewhere else, then run again.' -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    if ($OutputIsoPath) {
        Write-HostTimestamp "Output ISO     : $OutputIsoPath" -ForegroundColor Green
        if ($OutputIsoPath -notmatch '(?i)\.iso$') {
            Write-HostTimestamp '  That name does not end in .iso, so nothing will recognise the file as an image.' -ForegroundColor Yellow
        }
        if (Test-Path -LiteralPath $OutputIsoPath -PathType Leaf) {
            Write-HostTimestamp '  An ISO already exists at that path and will be replaced.' -ForegroundColor Yellow
        }
    }
    else {
        Write-HostTimestamp "Output folder  : $OutputDir" -ForegroundColor Green
    }
    # A mapped drive or a share is writable here yet absent under the scheduled task's logon session.
    $OutputIsRemote = Test-RemotePath -Path $OutputDir
    if ($OutputIsRemote) {
        Write-HostTimestamp '  That is a network location. Drive mappings belong to a logon session, so a scheduled run may not see it. A UNC path is the safer choice.' -ForegroundColor Yellow
        Write-HostTimestamp "  The ISO will be built in $IsoStageDir and copied there once it is finished, so a share that stalls cannot cost the whole build."
    }
    # Only worth saying when the ISO lands somewhere other than the working drive, which was measured above.
    $OutputQualifier = try { Split-Path -Path $OutputDir -Qualifier -ErrorAction SilentlyContinue } catch { $null }
    $WorkQualifier   = try { Split-Path -Path $WorkRoot -Qualifier -ErrorAction SilentlyContinue } catch { $null }
    if ($OutputQualifier -and $OutputQualifier -ne $WorkQualifier) {
        $OutputFreeGB = Get-DriveFreeGB -Path $OutputDir
        if ($null -ne $OutputFreeGB -and $OutputFreeGB -lt 12) {
            Write-HostTimestamp "  Only $OutputFreeGB GB is free there, and a finished ISO is usually 5 to 8 GB." -ForegroundColor Yellow
        }
    }
    Write-Host $LineBreak
}
if ($RecoveryIsoDir -and -not $ListEditions -and -not $CheckOnly) {
    $RecoveryProblem = Get-OutputPathProblem -Directory $RecoveryIsoDir -FilePath $RecoveryIsoFile
    if ($RecoveryProblem) {
        Write-HostTimestamp 'The recovery ISO could not be written where it is meant to go.' -ForegroundColor Red
        Write-HostTimestamp "  $RecoveryProblem" -ForegroundColor Red
        Write-HostTimestamp '  Fix the destination or point -RecoveryIsoPath somewhere else, then run again.' -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    Write-HostTimestamp "Recovery ISO   : $(if ($RecoveryIsoFile) { $RecoveryIsoFile } else { "$RecoveryIsoDir (generated name)" })" -ForegroundColor Green
    Write-Host $LineBreak
}

#endregion

#region Validate the unattended answer file
$ResolvedUnattend = $null
$UnattendText = $null
if ($UnattendPath) {
    if (-not (Test-Path -LiteralPath $UnattendPath -PathType Leaf)) {
        Write-HostTimestamp "The answer file '$UnattendPath' does not exist. Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $ResolvedUnattend = (Resolve-Path -LiteralPath $UnattendPath).Path
    $UnattendDoc = New-Object System.Xml.XmlDocument
    $UnattendDoc.XmlResolver = $null  # do not resolve external entities (XXE)
    try {
        $UnattendDoc.Load($ResolvedUnattend)
    }
    catch {
        Write-HostTimestamp "The answer file '$ResolvedUnattend' is not valid XML: $($_.Exception.Message). Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $UnattendText = $UnattendDoc.OuterXml
    # Hashed for the build stamp: editing the answer file in place has to force a rebuild even though its
    # path never changed.
    $script:UnattendHash = Get-TextSha256 -Text $UnattendText
    Write-HostTimestamp "Answer file    : $ResolvedUnattend" -ForegroundColor Green
    if ($UnattendDoc.DocumentElement.Name -ne 'unattend') {
        Write-HostTimestamp "  Warning: the root element is <$($UnattendDoc.DocumentElement.Name)>, not <unattend>. Windows Setup will ignore this file." -ForegroundColor Yellow
    }
    if ($UnattendText -match '(?i)<(Password|AdministratorPassword|ProductKey)\b') {
        Write-HostTimestamp '  NOTE: this answer file contains password/product key elements. Windows stores these in plain text or base64, and the finished ISO is not encrypted - anyone who can read the ISO can recover them.' -ForegroundColor Yellow
    }
    Write-Host $LineBreak
}

#endregion

#region Validate the driver folder
$ResolvedDriverPath = $null
if ($DriverPath) {
    if (-not (Test-Path -LiteralPath $DriverPath -PathType Container)) {
        Write-HostTimestamp "The driver folder '$DriverPath' does not exist. Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $ResolvedDriverPath = (Resolve-Path -LiteralPath $DriverPath).Path
    $script:DriverInfFiles = @(Get-ChildItem -LiteralPath $ResolvedDriverPath -Filter '*.inf' -File -Recurse -Force -ErrorAction SilentlyContinue |
            Sort-Object -Property FullName)
    if ($script:DriverInfFiles.Count -eq 0) {
        Write-HostTimestamp "No .inf files were found anywhere under '$ResolvedDriverPath'. Extract the vendor's driver package first - an .exe or .msi installer cannot be injected into an image." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    # Hashed for the build stamp: dropping a newer driver in has to force a rebuild even though the path
    # never changed.
    $script:DriverHash = Get-FolderContentHash -Records @(Get-FolderFileRecords -Path $ResolvedDriverPath)
    $DriverSizeMB = [math]::Round((Get-ChildItem -LiteralPath $ResolvedDriverPath -File -Recurse -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum / 1MB, 1)
    Write-HostTimestamp "Drivers        : $($script:DriverInfFiles.Count) .inf package(s) in $ResolvedDriverPath ($DriverSizeMB MB)" -ForegroundColor Green
    if ($AllowUnsignedDrivers) {
        Write-HostTimestamp '  -AllowUnsignedDrivers is set, so DISM will accept drivers the image does not trust. 64-bit Windows still refuses to load an unsigned driver at boot unless test signing is on.' -ForegroundColor Yellow
    }
    # WinPE runs entirely from a RAM disk, so a large driver set in boot.wim can leave a machine unable to
    # start Setup at all.
    if ($DriverSizeMB -gt 500) {
        Write-HostTimestamp "  That is a large set to add to boot.wim, which Windows Setup loads into memory. Consider narrowing it to the storage and network drivers Setup actually needs." -ForegroundColor Yellow
    }
    Write-Host $LineBreak
}

#endregion

#region Validate the extra files folder
$ResolvedExtraFiles = $null
if ($ExtraFilesPath) {
    if (-not (Test-Path -LiteralPath $ExtraFilesPath -PathType Container)) {
        Write-HostTimestamp "The extra files folder '$ExtraFilesPath' does not exist. Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $ResolvedExtraFiles = (Resolve-Path -LiteralPath $ExtraFilesPath).Path
    # Hashed and listed here rather than during the copy, so the run is priced and the rebuild decision is
    # made before anything is extracted.
    $script:ExtraFileRecords = @(Get-FolderFileRecords -Path $ResolvedExtraFiles)
    if ($script:ExtraFileRecords.Count -eq 0) {
        Write-HostTimestamp "The extra files folder '$ResolvedExtraFiles' is empty. Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }
    $script:ExtraFilesHash = Get-FolderContentHash -Records $script:ExtraFileRecords
    $ExtraSizeMB = [math]::Round((($script:ExtraFileRecords | ForEach-Object { $_['SizeKB'] } | Measure-Object -Sum).Sum) / 1024, 1)
    Write-HostTimestamp "Extra files    : $($script:ExtraFileRecords.Count) file(s) in $ResolvedExtraFiles ($ExtraSizeMB MB), copied to the root of the ISO" -ForegroundColor Green
    Write-Host $LineBreak
}

#endregion

#region Interactive confirmation
if ($RecoveryIsoOnly -and -not $Unattended -and -not $SkipInteractive -and -not $ListEditions) {
    Write-HostLog 'This tool builds a recovery ISO that boots straight into the Windows Recovery Environment. It will:'
    if ($IsoPath) { Write-HostLog "  - Use the ISO you provided: $IsoPath" }
    else { Write-HostLog "  - Use the ISO it finds in the download folder: $DlDir" }
    Write-HostLog '  - Read the recovery image out of that ISO without extracting or servicing anything else'
    if (-not ($SkipUpdates -or $SkipServicing -or $SkipWinRE)) {
        Write-HostLog '  - Download the latest Safe OS Dynamic Update from the Microsoft Update Catalog and apply it to the recovery image'
    }
    Write-HostLog "  - Write the recovery ISO to $(if ($RecoveryIsoFile) { $RecoveryIsoFile } else { $RecoveryIsoDir })"
    if ($AutoClean) {
        Write-HostLog "  - DELETE all but the newest $KeepIsoCount generated recovery ISOs in that folder (-AutoClean)" -ForegroundColor Yellow
    }
    Write-Host ''
    Write-HostLog 'This usually takes minutes rather than hours. Nothing on this PC is changed.' -ForegroundColor Yellow
    Write-Host ''
    $Confirm = Read-Host "Type 'Y' to continue, or anything else to cancel"
    if ($Confirm -notin @('Y', 'y', 'Yes', 'yes')) {
        Write-HostTimestamp 'Operation cancelled by user.' -ForegroundColor Yellow
        Stop-RunLogging | Out-Null
        exit 0
    }
    Write-Host $LineBreak
}
if (-not $Unattended -and -not $SkipInteractive -and -not $ListEditions -and -not $CheckOnly -and -not $RecoveryIsoOnly) {
    Write-HostLog "This tool builds an updated Windows installation ISO. It will:"
    if ($IsoPath) {
        Write-HostLog "  - Use the ISO you provided: $IsoPath"
    }
    elseif ($script:EffectiveServer) {
        Write-HostLog "  - Use the Windows Server ISO it finds in the download folder: $DlDir"
        Write-HostLog "      NOTE: Server media cannot be downloaded automatically, so drop the ISO in that folder or re-run with -IsoPath." -ForegroundColor Yellow
    }
    elseif ($UseFido) {
        Write-HostLog "  - Download the matching official Windows $WindowsVersion ISO from Microsoft (~8 GB)"
        Write-HostLog "      TIP: Microsoft can rate-limit/block repeated ISO downloads. The script retries, and can then offer Microsoft's Media Creation Tool instead. To skip all that, download the ISO yourself and re-run with -IsoPath." -ForegroundColor Yellow
    }
    elseif ($UseMct) {
        Write-HostLog "  - Open Microsoft's Media Creation Tool so you can download the ISO with it (~8 GB)"
        Write-HostLog "      NOTE: MCT has no headless mode, so you click through its last few pages and save the ISO into the download folder. The script waits, then picks it up." -ForegroundColor Yellow
    }
    else {
        Write-HostLog "  - Use the ISO it finds in the download folder: $DlDir"
        Write-HostLog "      NOTE: no ISO is downloaded automatically. Drop one into that folder or re-run with -IsoPath, or add -UseFido to have the script fetch one from Microsoft." -ForegroundColor Yellow
    }
    Write-HostLog "  - Extract it to $ExtractDir"
    if ($KeepEditions -and $KeepEditions.Count -gt 0) {
        Write-HostLog "  - Keep ONLY these editions in the final ISO (remove the rest): $($KeepEditions -join ', ')" -ForegroundColor Yellow
    }
    elseif ($KeepAllEditions) {
        Write-HostLog "  - Keep ALL editions in the final ISO (-KeepAllEditions)"
    }
    else {
        $EditionRule = if ($script:EffectiveServer) { 'the most upgradeable edition (Standard over Datacenter, and the Desktop Experience over Server Core)' } else { 'Enterprise, Pro and Home, whichever of them this media carries' }
        Write-HostLog "  - Keep ONLY $EditionRule to speed up the build. Use -KeepAllEditions to keep them all" -ForegroundColor Yellow
    }
    if (-not $SkipUpdates) {
        if ($UpdatePath) {
            Write-HostLog "  - Integrate the update packages found in: $UpdatePath"
        }
        else {
            Write-HostLog "  - Download the latest cumulative update(s)$(if (-not $SkipDotNet) { ' and the latest .NET cumulative update' }) from the Microsoft Update Catalog"
            Write-HostLog "      (the cumulative update is skipped entirely if the image already has that build)"
            if ($ReapplyUpdates) {
                Write-HostLog "  - Integrate every update even if the image already has it (-ReapplyUpdates)" -ForegroundColor Yellow
                Write-HostLog "      WARNING: this may leave the media's Setup binaries mismatched with boot.wim, which can stop Windows 11 Setup Dynamic Update from completing" -ForegroundColor Yellow
            }
            else {
                Write-HostLog "      (and if it does, the .NET update, Dynamic Updates and boot.wim are left untouched too)"
            }
            if ($VerifyPatchLevel) {
                Write-HostLog "  - Mount the image read-only to confirm its real patch level before deciding (-VerifyPatchLevel)"
            }
            if ($IncludePreview) {
                Write-HostLog "  - Allow preview updates to be selected (-IncludePreview): the media can end up on a build Windows Update will not offer until next month" -ForegroundColor Yellow
            }
            if ($IgnoreOfflineUpdateCap) {
                Write-HostLog "  - Ignore the offline update cap (-IgnoreOfflineUpdateCap): media past the end of support gets an Extended Security Update" -ForegroundColor Yellow
                Write-HostLog "      WARNING: this will likely break the build. ESU updates refuse an offline image, and there is no workaround for that here" -ForegroundColor Yellow
            }
            if (-not $SkipSetupDU) { Write-HostLog "  - Download the latest Setup Dynamic Update and apply it to the media's sources folder" }
        }
        Write-HostLog "  - Integrate the update(s) into install.wim ($Edition), boot.wim$(if (-not $SkipWinRE) { ', and winre.wim' })"
        Write-HostLog "  - Clean up and re-export the images to shrink them"
    }
    else {
        Write-HostLog "  - Skip update integration (-SkipUpdates) and just recompile the ISO"
    }
    if ($CompressEsd) {
        Write-HostLog "  - Export the image as install.esd with recovery compression (-CompressEsd): a much smaller ISO, but a slow export and the media cannot be serviced again afterwards" -ForegroundColor Yellow
    }
    if ($ExcludeWorkPathFromDefender) {
        Write-HostLog "  - Exclude the folders DISM works in from Defender real-time scanning while the build runs (-ExcludeWorkPathFromDefender), and remove the exclusions when it ends" -ForegroundColor Yellow
    }
    if ($StripImageResidue) {
        Write-HostLog "  - Strip the servicing residue out of each image (-StripImageResidue): not everything that looks like leftover state is, so install from this ISO once before you deploy from it" -ForegroundColor Yellow
    }
    if ($ResolvedDriverPath) {
        Write-HostLog "  - Inject $($script:DriverInfFiles.Count) driver package(s) from $ResolvedDriverPath into every serviced edition and into boot.wim index 2 (Windows Setup)" -ForegroundColor Yellow
    }
    if ($ResolvedUnattend) {
        Write-HostLog "  - Place your answer file on the media as autounattend.xml, so Setup runs unattended: $ResolvedUnattend" -ForegroundColor Yellow
    }
    if ($ResolvedExtraFiles) {
        Write-HostLog "  - Copy the contents of $ResolvedExtraFiles onto the root of the ISO, replacing anything the media already had at the same path" -ForegroundColor Yellow
    }
    if ($RecoveryIsoPath) {
        Write-HostLog "  - Also build a recovery ISO that boots straight into the Windows Recovery Environment, written to $(if ($RecoveryIsoFile) { $RecoveryIsoFile } else { $RecoveryIsoDir })"
    }
    Write-HostLog "  - Recompile a new bootable ISO with oscdimg"
    if (-not $NoStamp) {
        Write-HostLog "  - Record a stamp of the finished build in $StampRoot, so a later run can tell that nothing has changed"
    }
    if ($AutoClean) {
        Write-HostLog "  - DELETE the update packages earlier builds downloaded, and every generated ISO except the newest $KeepIsoCount (-AutoClean)" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-HostLog "With the default settings this normally takes an hour or two from start to finish." -ForegroundColor Yellow
    Write-HostLog "This is disk- and time-intensive and needs a lot of free space. Nothing on this PC is changed." -ForegroundColor Yellow
    Write-Host ""
    $Confirm = Read-Host "Type 'Y' to continue, or anything else to cancel"
    if ($Confirm -notin @('Y', 'y', 'Yes', 'yes')) {
        Write-HostTimestamp 'Operation cancelled by user.' -ForegroundColor Yellow
        Stop-RunLogging | Out-Null
        exit 0
    }
    Write-Host $LineBreak
}

#endregion

#region Locate oscdimg early so we fail fast if the ISO cannot be recompiled (not needed for -ListEditions)
$Oscdimg = $null
if (-not $ListEditions -and -not $CheckOnly) {
    Invoke-Task -Description 'Locating oscdimg.exe (Windows ADK Deployment Tools)...' -ScriptBlock {
        $script:Oscdimg = Find-Oscdimg
        if ($script:Oscdimg) {
            Write-HostTimestamp "  Found oscdimg: $($script:Oscdimg)" -ForegroundColor Green
        }
        else {
            # Grab the single ~150 KB executable straight from Microsoft's symbol server first, and only
            # fall back to the full ADK install (which is hundreds of MB) if that fails.
            if (-not $SkipOscdimgDownload) {
                Write-HostTimestamp '  oscdimg was not found. Downloading a standalone copy from Microsoft...' -ForegroundColor Yellow
                $script:Oscdimg = Get-OscdimgDownload
                if ($script:Oscdimg) { Write-HostTimestamp "  Downloaded oscdimg: $($script:Oscdimg)" -ForegroundColor Green }
            }
            if (-not $script:Oscdimg -and $InstallAdk) {
                Write-HostTimestamp '  Installing the Windows ADK Deployment Tools...' -ForegroundColor Yellow
                $script:Oscdimg = Install-AdkDeploymentTools
                if ($script:Oscdimg) { Write-HostTimestamp "  Installed. Found oscdimg: $($script:Oscdimg)" -ForegroundColor Green }
            }
        }
    }
    $Oscdimg = $script:Oscdimg
    if (-not $Oscdimg) {
        Write-HostTimestamp 'oscdimg.exe was not found and could not be downloaded. It is part of the Windows ADK "Deployment Tools" feature and is required to recompile the ISO.' -ForegroundColor Red
        Write-HostTimestamp 'Re-run with -InstallAdk to have this script download and install the ADK automatically, or install the Windows ADK (Deployment Tools) manually from Microsoft and re-run.' -ForegroundColor Yellow
        Stop-RunLogging | Out-Null
        exit 1
    }
}

#endregion

#region Obtain the ISO
$ResolvedIso = $null
if ($IsoPath) {
    if (Test-Path -LiteralPath $IsoPath -PathType Container) {
        $FolderIso = Find-SourceIso -Directory $IsoPath -Largest:$UseLargestIso
        if (-not $FolderIso) {
            Write-HostTimestamp "-IsoPath '$IsoPath' is a folder, but it holds no .iso larger than 3 GB. The search is not recursive, so an ISO in a subfolder is not found. Cannot continue." -ForegroundColor Red
            Stop-RunLogging | Out-Null
            exit 1
        }
        $ResolvedIso = $FolderIso.FullName
        $PickedBy = if ($UseLargestIso) { 'largest' } else { 'most recently modified' }
        Write-HostTimestamp "Using the $PickedBy ISO in '$IsoPath': $ResolvedIso ($([math]::Round($FolderIso.Length / 1GB, 2)) GB)" -ForegroundColor Green
    }
    elseif (Test-Path -LiteralPath $IsoPath -PathType Leaf) {
        $ResolvedIso = (Resolve-Path -LiteralPath $IsoPath).Path
        Write-HostTimestamp "Using the provided ISO: $ResolvedIso" -ForegroundColor Green
    }
    else {
        Write-HostTimestamp "The ISO path '$IsoPath' does not exist. Cannot continue." -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }

    # If the ISO sits on a cloud-synced or network path, copy it to the local download folder first.
    # Mounting and reading a placeholder or an SMB share during the long extraction is slow and unreliable,
    # while a local copy is not, and Mount-DiskImage wants a local file anyway. -CheckOnly only ever reads
    # the file to hash it, so it is not worth moving gigabytes for.
    $IsoIsCloud = ($ResolvedIso -match $CloudPattern -or $ResolvedIso -match '(?i)OneDrive')
    $IsoIsRemote = Test-RemotePath -Path $ResolvedIso
    $DlDirIsCloud = ($DlDir -match $CloudPattern -or $DlDir -match '(?i)OneDrive')
    if (($IsoIsCloud -or $IsoIsRemote) -and -not $DlDirIsCloud -and -not (Test-RemotePath -Path $DlDir) -and -not $CheckOnly) {
        $RemoteKind = if ($IsoIsRemote) { 'a network path' } else { 'a cloud-synced path' }
        $RemoteOrigin = $ResolvedIso
        $LocalIso = Join-Path -Path $DlDir -ChildPath (Split-Path -Leaf $ResolvedIso)
        $SourceLen = (Get-Item -LiteralPath $ResolvedIso).Length
        if ((Test-Path -LiteralPath $LocalIso) -and ((Get-Item -LiteralPath $LocalIso).Length -eq $SourceLen)) {
            Write-HostTimestamp "  A local copy already exists - using it: $LocalIso" -ForegroundColor Green
            $ResolvedIso = $LocalIso
            $script:SourceLocalCopy = $RemoteOrigin
        }
        else {
            try {
                Invoke-Task -Description "The ISO is on $RemoteKind, so it is copied to a local disk first ($([math]::Round($SourceLen / 1GB, 2)) GB): $LocalIso ..." -ScriptBlock {
                    Copy-LargeFile -Path $ResolvedIso -Destination $LocalIso
                    Write-HostTimestamp '  Copy complete.' -ForegroundColor Green
                }
                $ResolvedIso = $LocalIso
                $script:SourceLocalCopy = $RemoteOrigin
            }
            catch {
                Write-HostTimestamp "  Could not copy the ISO locally ($($_.Exception.Message)). Proceeding from $RemoteKind - this may be slow or fail." -ForegroundColor Yellow
            }
        }
    }
}
else {
    # Reuse an already-downloaded ISO in the download folder if present, otherwise resolve + download one.
    $ExistingIso = Find-SourceIso -Directory $DlDir -Largest:$UseLargestIso
    if ($ExistingIso) {
        $ResolvedIso = $ExistingIso.FullName
        Write-HostTimestamp "An ISO is already downloaded - reusing it: $ResolvedIso ($([math]::Round($ExistingIso.Length / 1GB, 2)) GB)" -ForegroundColor Green
    }
    else {
        # Neither Fido nor the Media Creation Tool offers Windows Server media, so a run that is expecting
        # it has nowhere to download from and cannot go any further without an ISO from the user.
        if ($script:EffectiveServer) {
            Write-HostTimestamp 'No Windows Server ISO was found, and Server media cannot be downloaded automatically (neither Fido nor the Media Creation Tool serves it).' -ForegroundColor Red
            Write-HostTimestamp '  Get the ISO from the Microsoft Evaluation Center, your Volume Licensing Service Center, or a Visual Studio subscription, then re-run with -IsoPath "C:\path\to\Server.iso"' -ForegroundColor Yellow
            Write-HostTimestamp "  or drop the .iso into the download folder and re-run - it is picked up automatically: $DlDir" -ForegroundColor Yellow
            Stop-RunLogging | Out-Null
            exit 1
        }
        # -CheckOnly answers a question, so it never spends 8 GB of bandwidth to do it.
        if ($CheckOnly) {
            Write-HostTimestamp 'No ISO is available locally, so there is nothing to compare against - a build is needed.' -ForegroundColor Yellow
            Stop-RunLogging | Out-Null
            exit 10
        }
        # Fido is opt-in, so without -UseFido this lands on the same fallbacks a blocked link request
        # would: the Media Creation Tool, or instructions for supplying the ISO by hand.
        if ($UseMct) {
            $ResolvedIso = Get-IsoViaMct -Version $WindowsVersion -Language $Language -Architecture $WinInfo.Architecture -DownloadDir $DlDir
            if (-not $ResolvedIso) {
                Write-HostTimestamp 'No ISO was produced with the Media Creation Tool. Cannot continue.' -ForegroundColor Red
                Stop-RunLogging | Out-Null
                exit 1
            }
        }
        else {
            if ($UseFido) {
                Invoke-Task -Description 'Obtaining the Windows ISO download link from Microsoft...' -ScriptBlock {
                    $script:IsoUrl = Get-WindowsIsoUrl -Version $WindowsVersion -Release $Release -Language $Language -Architecture $WinInfo.Architecture
                }
            }
            else {
                Write-HostTimestamp 'No ISO was supplied or found in the download folder, and nothing is downloaded automatically unless you ask for it.' -ForegroundColor Yellow
                Write-HostTimestamp '  Add -UseFido to have the script fetch the ISO from Microsoft, or -UseMct to get it with the Media Creation Tool.' -ForegroundColor Yellow
            }
            if (-not $script:IsoUrl) {
                if ($UseFido) {
                    Write-HostTimestamp 'Could not obtain a download link. Microsoft may be rate-limiting/blocking your IP for repeated ISO requests.' -ForegroundColor Yellow
                }

                # The Media Creation Tool uses different Microsoft endpoints, so it usually still works when
                # the download-link API is blocked - but it needs someone to click through its wizard.
                $CanPrompt = -not ($Unattended -or $SkipInteractive)
                if ($CanPrompt) {
                    Write-Host ''
                    $Answer = Read-Host "Microsoft's Media Creation Tool uses different servers and can fetch the ISO instead. Open it now? (Y/N)"
                    if ($Answer -match '(?i)^\s*(y|yes)\s*$') {
                        $ResolvedIso = Get-IsoViaMct -Version $WindowsVersion -Language $Language -Architecture $WinInfo.Architecture -DownloadDir $DlDir
                    }
                }
                else {
                    Write-HostTimestamp 'Re-run interactively (without -Unattended/-SkipInteractive) and this script can open the Media Creation Tool for you, or pass -UseMct.' -ForegroundColor Yellow
                }

                if (-not $ResolvedIso) {
                    Write-HostTimestamp 'Download the ISO yourself from https://www.microsoft.com/software-download, then either re-run with -IsoPath "C:\path\to\Windows.iso"' -ForegroundColor Yellow
                    Write-HostTimestamp "or simply drop the .iso into the download folder and re-run - it is picked up automatically: $DlDir" -ForegroundColor Yellow
                    Stop-RunLogging | Out-Null
                    exit 1
                }
            }
        }

        if (-not $ResolvedIso) {
            $FileName = $null
            try { $FileName = [System.IO.Path]::GetFileName(([Uri]$script:IsoUrl).AbsolutePath) } catch { }
            if (-not $FileName -or $FileName -notmatch '\.iso$') {
                $FileName = "Windows$WindowsVersion`_$Language`_$($WinInfo.Architecture).iso"
            }
            $ResolvedIso = Join-Path -Path $DlDir -ChildPath $FileName

            Invoke-Task -Description "Downloading the Windows $WindowsVersion ISO to $ResolvedIso ..." -ScriptBlock {
                if (-not (Get-FileDownload -Url $script:IsoUrl -Destination $ResolvedIso)) {
                    Write-HostTimestamp 'ISO download failed. Microsoft may be rate-limiting/blocking your IP for repeated ISO requests.' -ForegroundColor Red
                    Write-HostTimestamp 'Download the ISO yourself from https://www.microsoft.com/software-download and re-run with -IsoPath "C:\path\to\Windows.iso".' -ForegroundColor Yellow
                    Stop-RunLogging | Out-Null
                    exit 1
                }
                $SizeGB = [math]::Round((Get-Item -LiteralPath $ResolvedIso).Length / 1GB, 2)
                if ($SizeGB -lt 3) {
                    Write-HostTimestamp "The downloaded file is only $SizeGB GB - that is too small to be a Windows ISO. The download likely failed." -ForegroundColor Red
                    Stop-RunLogging | Out-Null
                    exit 1
                }
                Write-HostTimestamp "  Download complete ($SizeGB GB)." -ForegroundColor Green
            }
        }
    }
}
Write-Host $LineBreak

#endregion

#region List editions and exit (-ListEditions)
# Mount the ISO (no full extraction needed) just to read the editions inside install.wim/esd, print them,
# then dismount and exit. Handy for picking -Edition / -KeepEditions values before a full build.
if ($ListEditions) {
    $ListMount = $null
    try {
        $ListMount = Mount-DiskImage -ImagePath $ResolvedIso -PassThru -ErrorAction Stop
        Start-Sleep -Seconds 2
        $ListDrive = ($ListMount | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
        if (-not $ListDrive) { $ListDrive = (Get-DiskImage -ImagePath $ResolvedIso | Get-Volume -ErrorAction SilentlyContinue).DriveLetter }
        if (-not $ListDrive) { throw 'Could not determine the drive letter of the mounted ISO.' }

        $ListImg = "$($ListDrive):\sources\install.wim"
        if (-not (Test-Path -LiteralPath $ListImg)) { $ListImg = "$($ListDrive):\sources\install.esd" }
        if (-not (Test-Path -LiteralPath $ListImg)) { throw 'No install.wim or install.esd was found on the ISO.' }

        Write-HostTimestamp "Editions inside $(Split-Path -Leaf $ListImg):" -ForegroundColor Cyan
        Get-WindowsImage -ImagePath $ListImg -ErrorAction Stop | ForEach-Object {
            Write-HostLog ("    [{0}] {1}" -f $_.ImageIndex, $_.ImageName)
        }
        Write-Host ''
        Write-HostLog 'Use these with -Edition (which to service) or -KeepEditions (which to keep in the final ISO).'
        Write-HostLog 'Example: -KeepEditions "Windows 11 Pro","Windows 11 Home"   or   -KeepEditions 6,1'
    }
    catch {
        Write-HostTimestamp "Could not list the editions: $($_.Exception.Message)" -ForegroundColor Red
    }
    finally {
        if ($ListMount) { Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue | Out-Null }
    }
    Write-Host $LineBreak
    Stop-RunLogging | Out-Null
    exit 0
}

#endregion

#region Build only the recovery ISO and exit (-RecoveryIsoOnly)
# A recovery ISO needs only the recovery image and the media's boot files, so the ISO is read in place
# rather than extracted, install.wim is never serviced, and the run ends here.
if ($RecoveryIsoOnly) {
    $RecoveryExit = 1
    $RecoveryMountedIso = $false
    $RecoveryBootManagers = Join-Path -Path $RecoveryMediaDir -ChildPath 'BootManagers'
    $script:RecoveryWinRe = $null
    $script:RecoveryIsoOutput = $null
    try {
        $Attached = Get-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue
        if (-not ($Attached -and $Attached.Attached)) {
            Mount-DiskImage -ImagePath $ResolvedIso -ErrorAction Stop | Out-Null
            $RecoveryMountedIso = $true
            Start-Sleep -Seconds 2
        }
        $IsoDrive = (Get-DiskImage -ImagePath $ResolvedIso | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
        if (-not $IsoDrive) { throw 'Could not determine the drive letter of the mounted ISO.' }
        $MediaRoot = "$($IsoDrive):\"
        $SourceImage = Join-Path -Path $MediaRoot -ChildPath 'sources\install.wim'
        if (-not (Test-Path -LiteralPath $SourceImage)) { $SourceImage = Join-Path -Path $MediaRoot -ChildPath 'sources\install.esd' }
        if (-not (Test-Path -LiteralPath $SourceImage)) { throw 'The ISO has no sources\install.wim or install.esd, so it is not Windows installation media.' }

        $ImageInfo = Get-WindowsImage -ImagePath $SourceImage -Index 1 -ErrorAction Stop
        $ImageBuild = if ("$($ImageInfo.Version)" -match '^\d+\.\d+\.(\d+)') { [int]$Matches[1] } else { 0 }
        $script:EffectiveServer = "$($ImageInfo.ImageName) $($ImageInfo.EditionId)" -match '(?i)server'
        if (-not $script:EffectiveServer -and $ImageBuild -gt 0) {
            $script:EffectiveWindowsVersion = if ($ImageBuild -ge 22000) { '11' } else { '10' }
        }
        $ImageArch = switch ($ImageInfo.Architecture) { 0 { 'x86' } 9 { 'x64' } 12 { 'arm64' } default { $WinInfo.Architecture } }
        $CatalogArch = switch ($ImageArch) { 'arm64' { 'ARM64' } 'x86' { 'x86' } default { 'x64' } }
        $RecoverySkipUpdate = $SkipUpdates -or $SkipServicing -or $SkipWinRE -or $ImageBuild -lt 10240
        Write-HostTimestamp "Image          : $($ImageInfo.ImageName), $($ImageInfo.Version), $ImageArch"
        Write-Host $LineBreak
        New-Item -ItemType Directory -Path $RecoveryMediaDir -Force -ErrorAction Stop | Out-Null

        Invoke-Task -Description 'Copying the recovery image out of the ISO...' -ScriptBlock {
            $MountSource = $SourceImage
            # DISM cannot mount an .esd. Every edition carries the same recovery image, so converting one is enough.
            if ($SourceImage -like '*.esd') {
                $MountSource = Join-Path -Path $RecoveryMediaDir -ChildPath 'install.wim'
                Write-HostTimestamp '  The media uses install.esd, so one edition is converted to a WIM first...'
                Export-WimImage -SourceImagePath $SourceImage -SourceIndex 1 -DestinationImagePath $MountSource -CompressionType Fast
            }
            $script:RecoveryFeatureName = if ($RecoverySkipUpdate) { $null } else { Resolve-FeatureUpdateName -Build $ImageBuild -WimPath $MountSource }
            $Staged = Join-Path -Path $RecoveryMediaDir -ChildPath 'winre.wim'
            try {
                Reset-MountDirectory -Path $MountDir -ImagePath $MountSource
                Mount-WindowsImage -ImagePath $MountSource -Index 1 -Path $MountDir -ReadOnly -ErrorAction Stop | Out-Null
                $Source = Join-Path -Path $MountDir -ChildPath 'Windows\System32\Recovery\winre.wim'
                if (-not (Test-Path -LiteralPath $Source)) { throw 'the image carries no Windows\System32\Recovery\winre.wim' }
                Copy-Item -LiteralPath $Source -Destination $Staged -Force -ErrorAction Stop
                # It is mounted read-write further down, so it cannot keep a read-only attribute from the media.
                Set-ItemProperty -LiteralPath $Staged -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
                $script:RecoveryWinRe = $Staged
            }
            finally {
                Dismount-ImageDiscard -Path $MountDir | Out-Null
                if (-not (Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.TrimEnd('\') -ieq $MountDir.TrimEnd('\') })) {
                    Remove-Item -LiteralPath $MountDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                if ($MountSource -ne $SourceImage) { Remove-Item -LiteralPath $MountSource -Force -ErrorAction SilentlyContinue }
            }
            $Re = Get-WinReVersion -WinReWim $Staged
            Write-HostTimestamp "  Copied the recovery image$(if ($Re) { " ($($Re.Version))" })." -ForegroundColor Green
        }

        if ($RecoverySkipUpdate) {
            Write-HostTimestamp 'The recovery image is used as the media shipped it, without the Safe OS Dynamic Update.' -ForegroundColor Yellow
            Write-Host $LineBreak
        }
        elseif ($script:EffectiveServer -and -not $script:RecoveryFeatureName) {
            # Without the release name the Server query matches every Server release, the same trap a full build stops on.
            Write-HostTimestamp "No release name is known for Server build $ImageBuild, so no catalog query can find its Safe OS Dynamic Update. The recovery image is used as the media shipped it." -ForegroundColor Yellow
            Write-Host $LineBreak
        }
        else {
            Invoke-Task -Description 'Looking for a Safe OS Dynamic Update for the recovery image...' -ScriptBlock {
                $Product = Get-CatalogProductQuery -FeatureUpdate $script:RecoveryFeatureName
                # Bounded by the cumulative update's date as in a full build, offline cap included, so both modes pick the same package.
                $Cap = @{}
                $Cutoff = Get-OfflineLcuCutoff -Build $ImageBuild
                if ($Cutoff) {
                    $Cap.NotAfter = $Cutoff
                }
                Write-OfflineLcuCapNote -Build $ImageBuild
                $Lcu = Get-CatalogLatestEntry -Query "Cumulative Update for $Product for $CatalogArch-based Systems" -TitleInclude '(?i)cumulative update (preview )?for (windows|microsoft server operating system)' -TitleExclude (Get-LcuTitleExclude) -AllowPreview:$IncludePreview @Cap
                $SafeOsArgs = Get-DynamicUpdateSearch -Product $Product -CatalogArch $CatalogArch
                $SafeOsArgs.DownloadDir = $DlDir
                $SafeOsArgs.DynamicUpdateKind = 'SafeOS'
                $SafeOsArgs.AllowPreview = $IncludePreview
                if ($Lcu -and $Lcu.LastUpdated) { $SafeOsArgs.NotAfter = $Lcu.LastUpdated }
                $script:SafeOs = Get-LatestCatalogPackage @SafeOsArgs
                if (-not $script:SafeOs) {
                    Write-HostTimestamp '  No Safe OS Dynamic Update was found, so the recovery image is used as the media shipped it.' -ForegroundColor Yellow
                }
            }

            if ($script:SafeOs) {
                Invoke-Task -Description 'Applying the Safe OS Dynamic Update to the recovery image...' -ScriptBlock {
                    $SafeOsKb = if ((Split-Path -Leaf "$(@($script:SafeOs)[-1])") -match '(?i)kb(\d{6,})') { $Matches[1] } else { $null }
                    if (-not $ReapplyUpdates -and (Test-WinReAlreadyCurrent -WinReWim $script:RecoveryWinRe -KbNumber $SafeOsKb)) { return }
                    $WinReMount = Join-Path -Path $WorkRoot -ChildPath 'WinREMount'
                    Reset-MountDirectory -Path $WinReMount -ImagePath $script:RecoveryWinRe
                    try {
                        Mount-WindowsImage -ImagePath $script:RecoveryWinRe -Index 1 -Path $WinReMount -ErrorAction Stop | Out-Null
                        $script:ImageUnserviceable = $false
                        Add-UpdateGroup -MountDir $WinReMount -Group @($script:SafeOs) -Label 'Safe OS Dynamic Update' | Out-Null
                        if ($script:ImageUnserviceable) { throw 'DISM reports the recovery image can no longer be serviced, so it was discarded' }
                        Write-HostTimestamp '      Cleaning up the recovery image component store (/StartComponentCleanup /ResetBase)...'
                        Invoke-Dism -ArgumentList "/Image:$WinReMount", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' | Out-Null
                        New-Item -ItemType Directory -Path $RecoveryBootManagers -Force -ErrorAction Stop | Out-Null
                        foreach ($Name in 'bootmgfw.efi', 'bootmgr.efi') {
                            $From = Join-Path -Path $WinReMount -ChildPath "Windows\Boot\EFI\$Name"
                            if (Test-Path -LiteralPath $From) { Copy-Item -LiteralPath $From -Destination $RecoveryBootManagers -Force -ErrorAction Stop }
                        }
                        Save-MountedImage -Path $WinReMount
                        $Re = Get-WinReVersion -WinReWim $script:RecoveryWinRe
                        if ($Re) { Write-HostTimestamp "  The recovery image is now at $($Re.Version)." -ForegroundColor Green }
                    }
                    catch {
                        # Not fatal, the recovery image the media shipped still makes a working recovery ISO.
                        Write-HostTimestamp "  The recovery image could not be serviced: $($_.Exception.Message). It is used as the media shipped it." -ForegroundColor Yellow
                        Dismount-ImageDiscard -Path $WinReMount | Out-Null
                        Remove-Item -LiteralPath $RecoveryBootManagers -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    finally {
                        if (-not (Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.TrimEnd('\') -ieq $WinReMount.TrimEnd('\') })) {
                            Remove-Item -LiteralPath $WinReMount -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            }
        }

        Invoke-Task -Description 'Building the recovery ISO...' -ScriptBlock {
            $BootManagers = if (Test-Path -LiteralPath $RecoveryBootManagers) { $RecoveryBootManagers } else { $null }
            $script:RecoveryIsoOutput = New-RecoveryIso -WinReWim $script:RecoveryWinRe -BootSource $MediaRoot -BootManagerDir $BootManagers -Build $ImageBuild -Architecture $ImageArch
        }
        if ($AutoClean) {
            Invoke-Task -Description 'Cleaning up old recovery ISOs (-AutoClean)...' -ScriptBlock {
                Remove-StaleRecoveryIso -Directory $RecoveryIsoDir -KeepCount $KeepIsoCount -Protected @($script:RecoveryIsoOutput) | Out-Null
            }
        }
        $RecoveryExit = 0
    }
    catch {
        Write-HostTimestamp "The recovery ISO could not be built: $($_.Exception.Message)" -ForegroundColor Red
    }
    finally {
        if ($RecoveryMountedIso) { Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue | Out-Null }
        Remove-Item -LiteralPath $RecoveryMediaDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-HostTimestamp "Total run time: $(Format-Duration ((Get-Date) - $script:ScriptStartTime))" -ForegroundColor Cyan
    if ($RecoveryExit -eq 0) {
        $Summary = [ordered]@{ 'ISO' = $script:RecoveryIsoOutput }
        $FinishedIso = Get-Item -LiteralPath $script:RecoveryIsoOutput -ErrorAction SilentlyContinue
        if ($FinishedIso) { $Summary['Size'] = '{0:N0} MB' -f ($FinishedIso.Length / 1MB) }
        $Summary['Run time'] = Format-Duration ((Get-Date) - $script:ScriptStartTime)
        Write-SummaryBox -Title 'Done. Your recovery ISO is ready' -Rows $Summary
        Write-HostLog 'Boot it, or a USB stick written from it, and it opens straight to the Windows Recovery Environment.'
    }
    Write-Host $LineBreak
    Complete-ConsoleRun -Failed:($RecoveryExit -ne 0)
    if (-not $Unattended -and -not $SkipInteractive) {
        Read-Host -Prompt 'Press enter to exit'
    }
    Stop-RunLogging | Out-Null
    exit $RecoveryExit
}

#endregion

#region Has anything actually changed? (build stamp check)
# A full build is an hour or more of disk and CPU, so before any of it starts this run is compared with
# the stamp the last successful build left behind: the source ISO's hash, the build-affecting parameters,
# and the newest packages the Microsoft Update Catalog is offering. If all of those still match and last
# run's ISO is still on disk, there is nothing to gain from doing it again.
$script:StampSourceHash    = $null
$script:ExpectedUpdateSet  = $null
$script:ExpectedUpdateFor  = $null
$script:StampUpdateFiles   = @()
if (-not $NoStamp) {
    Invoke-Task -Description 'Checking the build stamp to see whether anything has changed...' -ScriptBlock {
        $script:PreviousStamp = Get-PreviousBuildStamp
        $script:StampSourceHash = Get-SourceIsoHash -Path $ResolvedIso -Stamp $script:PreviousStamp

        # The catalog queries need the feature update and architecture of the image, and reading those
        # means extracting the ISO - the very thing we are trying to avoid. The last stamp already knows
        # them, and they cannot change while the source ISO's hash stays the same.
        if ($script:PreviousStamp -and $script:PreviousStamp.Image) {
            $StampFeature = "$($script:PreviousStamp.Image.FeatureUpdate)"
            $StampArch    = "$($script:PreviousStamp.Image.CatalogArch)"
            # Same correction as below, taken from the last stamp's recorded build instead of a mount,
            # since that is the whole point of this pre-extraction check.
            $StampBuild = if ($script:PreviousStamp.Image.Build) { [int]$script:PreviousStamp.Image.Build } else { 0 }
            if (-not $script:EffectiveServer) {
                $script:EffectiveWindowsVersion = if ($StampBuild -ge 22000) { '11' } elseif ($StampBuild -gt 0) { '10' } else { $WindowsVersion }
            }
            $script:ExpectedUpdateSet = Get-ExpectedUpdateSet -FeatureName $StampFeature -CatalogArch $StampArch -Build $StampBuild
            $script:ExpectedUpdateFor = "$StampFeature|$StampArch"

            # Says out loud that the catalog really was queried - a run that finishes in a second
            # otherwise looks like it only compared local files and never asked Microsoft anything.
            if ($script:ExpectedUpdateSet -and -not $SkipUpdates -and -not $SkipServicing -and -not $UpdatePath) {
                $Listed = @($script:ExpectedUpdateSet | ForEach-Object { $_ -replace '^(\w+)=(.+)@(.+)$', '$1 $2 (published $3)' })
                Write-HostTimestamp "  The Microsoft Update Catalog was checked for $(Get-CatalogProductQuery -FeatureUpdate $StampFeature) $StampArch, newest available:"
                foreach ($Item in $Listed) { Write-HostTimestamp "    $Item" }
            }
        }

        $script:StampDecision = Test-RebuildNeeded -Stamp $script:PreviousStamp -SourceHash $script:StampSourceHash `
            -ParameterSet (Get-BuildParameterSet) -ExpectedUpdates $script:ExpectedUpdateSet -IgnoreMissingIso:$IgnoreMissingIso
        foreach ($Reason in $script:StampDecision.Reasons) { Write-HostTimestamp "  - $Reason" }
        if (-not $script:StampDecision.Rebuild) { Write-HostTimestamp '  Everything matches the last build.' -ForegroundColor Green }
    }

    if ($CheckOnly) {
        if ($script:StampDecision.Rebuild) {
            Write-HostTimestamp 'A rebuild is needed (exit code 10).' -ForegroundColor Yellow
            Stop-RunLogging | Out-Null
            exit 10
        }
        Write-HostTimestamp 'Nothing has changed, so no rebuild is needed (exit code 0).' -ForegroundColor Green
        Stop-RunLogging | Out-Null
        exit 0
    }

    if (-not $script:StampDecision.Rebuild) {
        if ($Force) {
            Write-HostTimestamp 'Nothing has changed since the last build, but -Force was specified - building anyway.' -ForegroundColor Yellow
            # The step above already ended with a rule, so only a line printed after it needs another.
            Write-Host $LineBreak
        }
        else {
            Write-HostTimestamp 'Nothing has changed since the last build, so this run has nothing to do.' -ForegroundColor Green
            if ($script:PreviousStamp -and $script:PreviousStamp.Output) {
                $LastIso = "$($script:PreviousStamp.Output.Path)"
                if (Test-Path -LiteralPath $LastIso -PathType Leaf) {
                    Write-HostTimestamp "The ISO from that build is still current: $LastIso" -ForegroundColor Green
                }
                else {
                    # Only -IgnoreMissingIso gets here with the ISO gone.
                    Write-HostTimestamp "The ISO from that build is still current, though it is no longer at $LastIso."
                }
            }
            Write-HostTimestamp 'Use -Force to build anyway.'
            if ($AutoClean) {
                Invoke-Task -Description 'Cleaning up old downloads and ISOs (-AutoClean)...' -ScriptBlock {
                    Invoke-AutoClean -CurrentStamp $script:PreviousStamp -History (Get-BuildStampHistory) -KeepIsoCount $KeepIsoCount -Protected @($ResolvedIso)
                }
            }
            else { Write-Host $LineBreak }
            Stop-RunLogging | Out-Null
            exit 0
        }
    }
}
elseif ($CheckOnly) {
    Write-HostTimestamp '-CheckOnly needs the build stamps to compare against, but -NoStamp turned them off. Assuming a rebuild is needed (exit code 10).' -ForegroundColor Yellow
    Stop-RunLogging | Out-Null
    exit 10
}

#endregion

$WimCompression = if ($FastCompression) { 'Fast' } else { 'Max' }

# Added here, at the first heavy disk work, rather than at startup, so a run that stops early (nothing has
# changed, -CheckOnly, -ListEditions) never changes Defender's settings at all.
if ($ExcludeWorkPathFromDefender) {
    Add-WorkPathDefenderExclusion -WorkRoot $WorkRoot
    Write-Host $LineBreak
}

#region Extract the ISO to the working folder
$MountedImage = $null
try {
    Invoke-Task -Description "Mounting the ISO to copy its contents: $ResolvedIso ..." -ScriptBlock {
        # If a previous attempt left this ISO mounted, dismount it before mounting again. If that
        # dismount fails (or the image will not release), do NOT proceed on a stale/duplicate mount -
        # throw so the outer catch aborts the whole run.
        $Existing = Get-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue
        if ($Existing -and $Existing.Attached) {
            Write-HostTimestamp '  This ISO is still mounted from a previous attempt - dismounting it first...' -ForegroundColor Yellow
            try {
                Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction Stop | Out-Null
                Start-Sleep -Seconds 2
            }
            catch {
                throw "The ISO is still mounted from a previous attempt and could not be dismounted: $($_.Exception.Message). Aborting."
            }
            if ((Get-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue).Attached) {
                throw 'The ISO is still mounted from a previous attempt and could not be dismounted. Aborting.'
            }
        }
        # Script scope is where this section runs, so the catch and finally below see the mount even when a
        # line after it throws.
        $script:MountedImage = Mount-DiskImage -ImagePath $ResolvedIso -PassThru -ErrorAction Stop
        Start-Sleep -Seconds 2

        $Letter = ($script:MountedImage | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
        if (-not $Letter) {
            $Letter = (Get-DiskImage -ImagePath $ResolvedIso | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
        }
        if (-not $Letter) { throw 'Could not determine the drive letter of the mounted ISO.' }
        $script:DriveLetter = $Letter
        # Inside the step, so it is reported with the step rather than on its own after it.
        Write-HostTimestamp "  ISO mounted at $($Letter):\" -ForegroundColor Green
    }

    if (-not (Test-Path -LiteralPath "$($DriveLetter):\sources\install.wim") -and
        -not (Test-Path -LiteralPath "$($DriveLetter):\sources\install.esd")) {
        throw 'The mounted image has no sources\install.wim or install.esd - this is not a Windows installation ISO.'
    }

    Invoke-Task -Description "Extracting the ISO contents to $ExtractDir ..." -ScriptBlock {
        if (Test-Path $ExtractDir) { Remove-Item -LiteralPath $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $ExtractDir -Force -ErrorAction Stop | Out-Null
        # robocopy mirrors the whole media reliably (long paths, retries). /NP keeps the log readable.
        $RoboArgs = @("$($DriveLetter):\", $ExtractDir, '/E', '/COPY:DAT', '/R:2', '/W:2', '/NFL', '/NDL', '/NP', '/NJH', '/NJS')
        & robocopy.exe @RoboArgs | Out-Null
        # robocopy exit codes 0-7 indicate success, while 8+ indicates a real failure.
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed to copy the ISO contents (exit code $LASTEXITCODE)." }
        Write-HostTimestamp '  Extraction complete.' -ForegroundColor Green
        # Dismounted here, so it is reported as part of the step. The finally below only cleans up after a failure.
        Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue | Out-Null
        $script:MountedImage = $null
        Write-HostTimestamp '  Dismounted the source ISO.'
    }
}
catch {
    Write-HostTimestamp "Could not extract the ISO: $($_.Exception.Message)" -ForegroundColor Red
    if ($MountedImage) { Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue | Out-Null }
    Stop-RunLogging | Out-Null
    exit 1
}
finally {
    if ($MountedImage) { Dismount-DiskImage -ImagePath $ResolvedIso -ErrorAction SilentlyContinue | Out-Null }
}

# The copied wim files inherit the read-only attribute from the optical media, so clear it to let DISM
# mount and commit changes.
Get-ChildItem -Path (Join-Path $ExtractDir 'sources') -Filter '*.wim' -File -ErrorAction SilentlyContinue |
    ForEach-Object { try { Set-ItemProperty -LiteralPath $_.FullName -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue } catch { } }

$InstallWimExtracted = Join-Path $ExtractDir 'sources\install.wim'
$InstallEsdExtracted = Join-Path $ExtractDir 'sources\install.esd'
$BootWim = Join-Path $ExtractDir 'sources\boot.wim'

# If the media ships install.esd (compressed), convert it to an editable install.wim so DISM can service
# it. Servicing is done against a WIM, and the ESD is a delivery-only format. Only the editions that will
# survive into the final ISO are exported - each one costs several minutes, so exporting the rest just to
# delete them later is wasted time.
$script:EsdPreTrimmed = $false
# The install.wim that gets built here holds only the kept editions, so the ones the source media shipped
# are recorded before the export or nothing downstream can report them.
$script:SourceMediaEditions = @()
$script:SourceMediaDropped = @()
if (-not (Test-Path -LiteralPath $InstallWimExtracted) -and (Test-Path -LiteralPath $InstallEsdExtracted)) {
    # The starting size is the install.esd the media shipped, so the comparison at the end measures the ISO
    # against the media it came from. The sample after the conversion below then only updates the finishing size.
    Add-WimSizeSample -Label 'install.wim' -Path $InstallEsdExtracted
    Invoke-Task -Description 'The media uses install.esd - converting it to an editable install.wim...' -ScriptBlock {
        $Images = @(Get-WindowsImage -ImagePath $InstallEsdExtracted -ErrorAction Stop)
        $script:SourceMediaEditions = @($Images | ForEach-Object { [ordered]@{ Index = [int]$_.ImageIndex; Name = "$($_.ImageName)" } })
        $Wanted = @($Images.ImageIndex)
        if ($KeepEditions -and $KeepEditions.Count -gt 0) {
            $EsdUnmatched = $null
            $Resolved = @(Resolve-EditionIndexes -Images $Images -Tokens $KeepEditions -Unmatched ([ref]$EsdUnmatched))
            # Anything unmatched is reported (and aborts the run) by the edition resolution further down.
            if ($Resolved.Count -gt 0 -and -not $EsdUnmatched) { $Wanted = $Resolved }
        }
        elseif (-not $KeepAllEditions -and $Images.Count -gt 1) {
            # The edition list is already in hand, so ask it rather than trusting the pre-extraction guess.
            $EsdIsServer = [bool](@($Images | Where-Object { "$($_.ImageName)" -match '(?i)server' }).Count)
            $Wanted = @(Select-DefaultEditions -Images $Images -ServerMedia:$EsdIsServer)
        }

        $Skipped = @($Images | Where-Object { $Wanted -notcontains [int]$_.ImageIndex })
        if ($Skipped.Count -gt 0) {
            Write-HostTimestamp "  Not exporting $($Skipped.Count) edition(s) that would only be removed again: $(($Skipped.ImageName) -join ', ')" -ForegroundColor Yellow
            $script:EsdPreTrimmed = $true
            $script:SourceMediaDropped = @($Skipped | ForEach-Object { "$($_.ImageName)" })
        }
        foreach ($Want in $Wanted) {
            $Img = $Images | Where-Object { [int]$_.ImageIndex -eq [int]$Want } | Select-Object -First 1
            if (-not $Img) { continue }
            Write-HostTimestamp "  Exporting index $($Img.ImageIndex): $($Img.ImageName) ..."
            Export-WimImage -SourceImagePath $InstallEsdExtracted -SourceIndex $Img.ImageIndex -DestinationImagePath $InstallWimExtracted -CompressionType $WimCompression
        }
        Remove-Item -LiteralPath $InstallEsdExtracted -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp '  Conversion complete.' -ForegroundColor Green
    }
}

if (-not (Test-Path -LiteralPath $InstallWimExtracted)) {
    Write-HostTimestamp 'No editable install.wim is present after extraction. Cannot continue.' -ForegroundColor Red
    Stop-RunLogging | Out-Null
    exit 1
}

# The starting sizes for the comparison at the end. On install.esd media the starting size was already taken
# from the ESD above, so this only records where the conversion left it.
Add-WimSizeSample -Label 'install.wim' -Path $InstallWimExtracted
Add-WimSizeSample -Label 'boot.wim' -Path $BootWim

#endregion

#region Determine the feature update / architecture from the image (for catalog searches)
$ImageInfo = $null
try { $ImageInfo = Get-WindowsImage -ImagePath $InstallWimExtracted -Index 1 -ErrorAction Stop } catch { }
$script:MediaLanguage = Get-MediaLanguage -ImageInfo $ImageInfo -MediaRoot $ExtractDir
$ImageBuild = 0
if ($ImageInfo -and $ImageInfo.Version -match '^\d+\.\d+\.(\d+)') { $ImageBuild = [int]$Matches[1] }
# The image is the source of truth for Server versus client, the same way catalog queries follow the
# image's own build rather than -WindowsVersion. EditionId is not localised, so this holds on non-English
# media too. Resolved before anything below reads it, because the catalog product name depends on it.
$WasGuessedServer = $script:EffectiveServer
$script:EffectiveServer = "$($ImageInfo.ImageName) $($ImageInfo.EditionId)" -match '(?i)server'
if ($ImageInfo -and $script:EffectiveServer -ne $WasGuessedServer) {
    $Media = "$($ImageInfo.ImageName) (edition '$($ImageInfo.EditionId)')"
    # Recognising the media is the design, not a correction, since a run assumes client media until it has the
    # image. Only -Server naming the wrong family is worth a warning.
    if ($Server -and -not $script:EffectiveServer) {
        Write-HostTimestamp "-Server was given, but this is client media: $Media. It is updated as client media." -ForegroundColor Yellow
    }
    elseif ($script:EffectiveServer) {
        Write-HostTimestamp "Recognised Windows Server media: $Media. The Windows Server updates are used."
    }
    else {
        Write-HostTimestamp "Recognised client media: $Media."
    }
}
# Catalog searches for client media go by the image's own build, not -WindowsVersion, so an ISO supplied
# with -IsoPath is queried correctly even when -WindowsVersion names the other family or was left default.
if (-not $script:EffectiveServer) {
    $script:EffectiveWindowsVersion = if ($ImageBuild -ge 22000) { '11' } elseif ($ImageBuild -gt 0) { '10' } else { $WindowsVersion }
}
# The WIM header carries the UBR as the "service pack build", so the image's exact patch level is known
# without mounting anything.
$ImageUbr = if ($ImageInfo -and $null -ne $ImageInfo.SPBuild) { [int]$ImageInfo.SPBuild } else { 0 }
# Only the catalog queries need the release name, so a run that is not going to make any is not charged the
# mount it would take to work one out for an unrecognised build.
$FeatureName =
    if (-not $ImageBuild) { $null }
    elseif ($SkipUpdates -or $SkipServicing -or $UpdatePath) { Get-FeatureUpdateName -Build $ImageBuild }
    else { Resolve-FeatureUpdateName -Build $ImageBuild -WimPath $InstallWimExtracted }
$ImageArch = switch ($ImageInfo.Architecture) { 0 { 'x86' } 9 { 'x64' } 12 { 'arm64' } default { $WinInfo.Architecture } }
$CatalogArch = switch ($ImageArch) { 'x64' { 'x64' } 'arm64' { 'ARM64' } 'x86' { 'x86' } default { 'x64' } }

# Version is usually already 4-part (10.0.26200.9168), but is 3-part on some media, so only add the UBR
# when it is missing.
$ImageVersionText = "$($ImageInfo.Version)"
if ($ImageUbr -and $ImageVersionText -match '^\d+\.\d+\.\d+$') { $ImageVersionText = "$ImageVersionText.$ImageUbr" }

Write-HostTimestamp "Image build    : $ImageVersionText$(if ($FeatureName) { " ($FeatureName)" })"
Write-HostTimestamp "Image arch     : $ImageArch"

# DISM on a Windows 10 or later host cannot service a Vista, 7 or 8 era image, and Microsoft never
# published cumulative updates for those releases either, so all that is possible on media that old is a
# straight repack.
if ($ImageBuild -gt 0 -and $ImageBuild -lt 10240) {
    $WillService = ((-not $SkipUpdates) -and (-not $SkipServicing)) -or $DriverPath
    Write-HostTimestamp "This image is build $ImageBuild, older than Windows 10 and Windows Server 2016 (build 10240)." -ForegroundColor $(if ($WillService) { 'Red' } else { 'Yellow' })
    if ($WillService) {
        Write-HostTimestamp '  DISM on this host cannot service an image that old, and the Microsoft Update Catalog has no cumulative update for it, so this run stops here.' -ForegroundColor Red
        Write-HostTimestamp '  Re-run with -SkipUpdates and without -DriverPath to repack the media unchanged, which still applies -UnattendPath, -ExtraFilesPath and the new volume label.' -ForegroundColor Yellow
        Stop-RunLogging | Out-Null
        exit 1
    }
    Write-HostTimestamp '  Nothing will be serviced, so no image is mounted and the media is only repacked.' -ForegroundColor Yellow
}
Write-Host $LineBreak

# The stamp check ran against the feature update/architecture recorded last time (or nothing at all on a
# first run). Now that the image itself has been read, the list of updates recorded in the new stamp is
# refreshed so the next run compares against the right thing.
if (-not $NoStamp -and $script:ExpectedUpdateFor -ne "$FeatureName|$CatalogArch") {
    Invoke-Task -Description 'Checking which updates the Microsoft Update Catalog is offering for this image...' -ScriptBlock {
        $script:ExpectedUpdateSet = Get-ExpectedUpdateSet -FeatureName $FeatureName -CatalogArch $CatalogArch -Build $ImageBuild
        $script:ExpectedUpdateFor = "$FeatureName|$CatalogArch"
        if ($script:ExpectedUpdateSet) { Write-HostTimestamp "  $($script:ExpectedUpdateSet -join ', ')" }
    }
}

#endregion

#region Gather the update packages to integrate
# Each entry in $UpdateGroups is an ordered array of related packages with the TARGET last (e.g. the LCU
# group is [checkpoint..., LCU]). Groups are applied independently with the documented sole-target method.
$UpdateGroups = New-Object System.Collections.Generic.List[object]
$SafeOsGroup = $null
# The groups that are a servicing stack update, which go in ahead of the rest and are labelled as such.
$script:ServicingStackFiles = New-Object System.Collections.Generic.List[string]
$script:SetupDu = $null
# The Safe OS KB and the builds it delivers, shared so the per-edition WinRE check asks the support page once.
$script:SafeOsKb = $null
$script:SafeOsTargets = $null

if ($SkipUpdates -or $SkipServicing) {
    Write-HostTimestamp 'Skipping update integration (-SkipUpdates was specified).' -ForegroundColor Yellow
    Write-Host $LineBreak
}
elseif ($UpdatePath) {
    $script:UpdateFiles = @()
    Invoke-Task -Description "Collecting update packages from $UpdatePath ..." -ScriptBlock {
        if (-not (Test-Path -LiteralPath $UpdatePath)) { throw "The update folder '$UpdatePath' does not exist." }
        $Found = Get-ChildItem -Path $UpdatePath -Include '*.msu', '*.cab' -File -Recurse -ErrorAction SilentlyContinue
        $script:UpdateFiles = @($Found | ForEach-Object { $_.FullName })
        if (-not $script:UpdateFiles -or $script:UpdateFiles.Count -eq 0) {
            throw "No .msu or .cab packages were found in '$UpdatePath'."
        }
        Write-HostTimestamp "  Found $($script:UpdateFiles.Count) package(s)." -ForegroundColor Green
    }
    # Treat the supplied files as one group ordered by KB ascending, so the latest (target) is applied last
    # and any prior checkpoints are staged alongside it.
    $OrderedUserFiles = @($script:UpdateFiles | Sort-Object { if ((Split-Path -Leaf $_) -match '(?i)kb(\d{6,})') { [int]$Matches[1] } else { 0 } })
    # A standalone servicing stack update usually has the lower KB, so in the group it would only be staged
    # beside the target and never applied. It goes in on its own, first.
    $UserRest = @()
    foreach ($File in $OrderedUserFiles) {
        if (Test-StandaloneServicingStack -Path $File -WorkDir $WorkRoot) {
            Write-HostTimestamp "  $(Split-Path -Leaf $File) is a servicing stack update, so it is applied on its own before the others." -ForegroundColor Green
            $UpdateGroups.Add(@($File))
            $script:ServicingStackFiles.Add($File)
        }
        else { $UserRest += $File }
    }
    if ($UserRest.Count -gt 0) { $UpdateGroups.Add($UserRest) }
    Write-Host $LineBreak
}
else {
    # Dropping the version token narrows a client query to the right product family, but the server one
    # becomes "Microsoft server operating system", which matches every release and would hand back the
    # newest Server LCU no matter how old this media is.
    if ($script:EffectiveServer -and -not $FeatureName) {
        Write-HostTimestamp "Neither this script nor the image itself could name the release build $ImageBuild belongs to, so there is no catalog query that can identify this media." -ForegroundColor Red
        Write-HostTimestamp '  Searching on the product name alone would return an update for a different Server release, which DISM would refuse to apply, so this run stops here.' -ForegroundColor Red
        Write-HostTimestamp '  Supply the packages yourself with -UpdatePath, or use -SkipUpdates to repack the media unchanged.' -ForegroundColor Yellow
        Stop-RunLogging | Out-Null
        exit 1
    }
    if (-not $FeatureName) {
        Write-HostTimestamp 'Could not determine the feature-update name from the image, so the catalog search may be less precise.' -ForegroundColor Yellow
    }

    Invoke-Task -Description 'Downloading the latest cumulative update from the Microsoft Update Catalog...' -ScriptBlock {
        # The monthly LCU is titled e.g. "2026-07 Cumulative Update for Windows 11 Version 25H2 for
        # x64-based Systems (KB...)" and classified as a Security Update. Restrict the match to real
        # cumulative updates and exclude the .NET / Dynamic Update entries the same query returns. The
        # optional "Preview" word has to be allowed through here, because whether a preview is acceptable
        # is -IncludePreview's decision to make, not this pattern's.
        $script:LcuCutoff = Get-OfflineLcuCutoff -Build $ImageBuild
        # The stamp check may have looked up the last build's cap, and this image is the one that counts.
        $script:OfflineLcuCapRecord = $null
        $Query = "Cumulative Update for $(Get-CatalogProductQuery -FeatureUpdate $FeatureName) for $CatalogArch-based Systems"
        $Include = '(?i)cumulative update (preview )?for (windows|microsoft server operating system)'
        $Exclude = Get-LcuTitleExclude
        $script:LcuUpToDate = $null
        $script:LcuSkippedBaselineOnly = $false
        $script:LcuReapplied = $false
        $script:LcuReleaseDate = $null
        $Cap = @{}
        if ($script:LcuCutoff) {
            $Cap.NotAfter = $script:LcuCutoff
        }
        Write-OfflineLcuCapNote -Build $ImageBuild
        $script:Lcu = Get-LatestCatalogPackage -Query $Query -DownloadDir $DlDir -TitleInclude $Include -TitleExclude $Exclude -AllowPreview:$IncludePreview -CurrentBuild $ImageBuild -CurrentUbr $ImageUbr -VerifyWimPath $InstallWimExtracted -VerifyPatchLevel:$VerifyPatchLevel -Reapply:$ReapplyUpdates -AlreadyCurrent ([ref]$script:LcuUpToDate) -BaselineOnly:$BaselineOnly -SelectedDate ([ref]$script:LcuReleaseDate) @Cap
        if (-not $script:Lcu -and -not $script:LcuUpToDate -and -not $script:EffectiveServer) {
            # Retry with a looser query (some releases omit the "Version xxHx" token in the title). Server
            # media is excluded because its product name without the version matches every Server release.
            $Query2 = "Cumulative Update for $(Get-CatalogProductQuery) for $CatalogArch-based Systems"
            Write-HostTimestamp "  Retrying with a broader query: $Query2" -ForegroundColor Yellow
            $script:Lcu = Get-LatestCatalogPackage -Query $Query2 -DownloadDir $DlDir -TitleInclude $Include -TitleExclude $Exclude -AllowPreview:$IncludePreview -CurrentBuild $ImageBuild -CurrentUbr $ImageUbr -VerifyWimPath $InstallWimExtracted -VerifyPatchLevel:$VerifyPatchLevel -Reapply:$ReapplyUpdates -AlreadyCurrent ([ref]$script:LcuUpToDate) -BaselineOnly:$BaselineOnly -SelectedDate ([ref]$script:LcuReleaseDate) @Cap
        }
    }
    if ($script:Lcu) {
        $UpdateGroups.Add(@($script:Lcu))
        if ($script:LcuReapplied) {
            Write-HostTimestamp 'WARNING: -ReapplyUpdates is integrating updates into media that already carries them. This may leave the Setup binaries on the media mismatched with the ones inside boot.wim, which can stop Windows 11 Setup Dynamic Update from completing when imaging a computer with Windows 11.' -ForegroundColor Yellow
            Write-Host $LineBreak
        }
    }
    elseif ($script:LcuUpToDate) {
        # Nothing will change the OS build now, so reuse the build already confirmed by the check.
        if (-not $script:FinalBuildString) { $script:FinalBuildString = $script:LcuUpToDate }
        $Patched = if ($script:OfflineLcuCapRecord -and $script:OfflineLcuCapRecord.Status -ne 'Ignored') { 'as far as an offline update can take it' } else { 'fully patched' }
        Write-HostTimestamp "The image is already $Patched ($script:LcuUpToDate), so no cumulative update is needed." -ForegroundColor Green
        Add-ServicingResult -Image 'install.wim, boot.wim, winre.wim and the media sources folder' -Package 'Cumulative, .NET, Setup and Safe OS Dynamic Updates' -Result 'Skipped' -Detail "The media is already at $script:LcuUpToDate, so it is left as it shipped"
        Write-HostTimestamp '  The .NET update, both Dynamic Updates and boot.wim are left exactly as the media shipped them, so its Setup files stay matched to its images. Use -ReapplyUpdates to integrate everything anyway.'
        Write-Host $LineBreak
    }
    elseif ($script:LcuSkippedBaselineOnly) {
        Write-HostTimestamp '  WARNING: no baseline cumulative update was found, so the image keeps the patch level of the source ISO. Supply the baseline package with -UpdatePath if that level is too old.' -ForegroundColor Yellow
        Write-Host $LineBreak
    }
    else {
        Write-HostTimestamp 'Could not obtain a cumulative update from the catalog. You can supply one with -UpdatePath, or use -SkipUpdates to just recompile the ISO.' -ForegroundColor Red
        Stop-RunLogging | Out-Null
        exit 1
    }

    if (-not $SkipDotNet -and -not $script:LcuUpToDate) {
        Invoke-Task -Description 'Downloading the latest .NET cumulative update from the Microsoft Update Catalog...' -ScriptBlock {
            $Query = "Cumulative Update for .NET Framework $(Get-CatalogProductQuery -FeatureUpdate $FeatureName) for $CatalogArch"
            $script:DotNet = Get-LatestCatalogPackage -Query $Query -DownloadDir $DlDir -TitleInclude '(?i)\.net framework' -TitleExclude '(?i)dynamic update' -AllowPreview:$IncludePreview
        }
        # One group each, because the packages are for different .NET versions (4.8 and 4.8.1 on Windows 10 and
        # Server 2022), not a checkpoint chain. Grouped, only the last one reached DISM.
        if ($script:DotNet) { foreach ($Package in @($script:DotNet)) { $UpdateGroups.Add(@($Package)) } }
        else {
            Write-HostTimestamp '  No .NET cumulative update was integrated (none found).' -ForegroundColor Yellow
            Write-Host $LineBreak
        }
    }

    # The Setup Dynamic Update is NOT applied to an image - it is expanded over the media's sources
    # folder, which is what keeps the loose Setup binaries, compatibility database and component
    # manifests in step with the serviced boot.wim. It is therefore kept out of $UpdateGroups.
    if (-not $SkipSetupDU -and -not $script:LcuUpToDate) {
        Invoke-Task -Description 'Downloading the latest Setup Dynamic Update from the Microsoft Update Catalog...' -ScriptBlock {
            # Bounded by the LCU's own release date, since a DU published after it can carry Setup logic
            # the LCU's servicing stack does not yet expect.
            $SetupDuArgs = Get-DynamicUpdateSearch -Product (Get-CatalogProductQuery -FeatureUpdate $FeatureName) -CatalogArch $CatalogArch
            $SetupDuArgs.DownloadDir = $DlDir
            $SetupDuArgs.DynamicUpdateKind = 'Setup'
            $SetupDuArgs.AllowPreview = $IncludePreview
            if ($script:LcuReleaseDate) { $SetupDuArgs.NotAfter = $script:LcuReleaseDate }
            $script:SetupDu = Get-LatestCatalogPackage @SetupDuArgs
        }
        if (-not $script:SetupDu) {
            Write-HostTimestamp '  No Setup Dynamic Update was found. The media Setup files will only be refreshed from boot.wim, which can make Windows Setup fail on the finished ISO.' -ForegroundColor Yellow
            if ($script:EffectiveServer) {
                Write-HostTimestamp '  Microsoft does not publish one for every Server release, so this can be expected on older Server media.'
            }
            Write-Host $LineBreak
        }
    }

    if (-not $SkipWinRE -and -not $script:LcuUpToDate) {
        Invoke-Task -Description 'Looking for a Safe OS Dynamic Update for the recovery image (WinRE)...' -ScriptBlock {
            # Windows 10 and Server title both kinds plain "Dynamic Update", so the kind is read off each
            # candidate's KB page (see Get-DynamicUpdateKind) rather than its title.
            # Bounded by the LCU's release date for the same reason the Setup DU is: a Safe OS package
            # published later targets a servicing stack this month's LCU has not put in the image yet.
            $SafeOsArgs = Get-DynamicUpdateSearch -Product (Get-CatalogProductQuery -FeatureUpdate $FeatureName) -CatalogArch $CatalogArch
            $SafeOsArgs.DownloadDir = $DlDir
            $SafeOsArgs.DynamicUpdateKind = 'SafeOS'
            $SafeOsArgs.AllowPreview = $IncludePreview
            if ($script:LcuReleaseDate) { $SafeOsArgs.NotAfter = $script:LcuReleaseDate }
            $script:SafeOs = Get-LatestCatalogPackage @SafeOsArgs
        }
        if ($script:SafeOs) {
            $SafeOsGroup = @($script:SafeOs)
            # Read off the package name so the per-edition check can ask the support page what build it delivers.
            foreach ($File in $SafeOsGroup) {
                if ((Split-Path -Leaf "$File") -match '(?i)kb(\d{6,})') { $script:SafeOsKb = $Matches[1]; break }
            }
        }
        else {
            Write-HostTimestamp '  No Safe OS Dynamic Update was found, so WinRE update integration will be skipped (per Microsoft, WinRE is patched with the Safe OS update, not the LCU).' -ForegroundColor Yellow
            Write-Host $LineBreak
        }
    }
}

# Everything that will be integrated, flattened for the build stamp (and so -AutoClean later knows which
# downloads belong to which build).
$script:StampUpdateFiles = @()
foreach ($Group in $UpdateGroups) { $script:StampUpdateFiles += @($Group) }
if ($script:SetupDu) { $script:StampUpdateFiles += @($script:SetupDu) }
if ($SafeOsGroup) { $script:StampUpdateFiles += @($SafeOsGroup) }
# Hashed here, once, because both the media tattoo and the build stamp describe the same packages.
$script:UpdateFileRecords = @(Get-UpdateFileRecords -Paths $script:StampUpdateFiles -DownloadDir $DlDir)

# The servicing stack bundled in a combined update goes in ahead of everything, rather than only after a
# 0x800F0823, because the attempt that discovers an out-of-date stack can leave the image unserviceable.
# Extracted once here instead of once per image, and after the stamp, because it is part of a file already in it.
$ServicingStackDir = Join-Path -Path $WorkRoot -ChildPath 'ServicingStack'
Remove-Item -LiteralPath $ServicingStackDir -Recurse -Force -ErrorAction SilentlyContinue
$BundledStacks = @()
foreach ($Group in $UpdateGroups.ToArray()) {
    $Target = "$(@($Group)[-1])"
    if ($Target -notmatch '(?i)\.msu$' -or $script:ServicingStackFiles.Contains($Target)) { continue }
    $Stack = $null
    try { $Stack = Expand-ServicingStack -PackagePath $Target -Destination (Join-Path -Path $ServicingStackDir -ChildPath ([IO.Path]::GetFileNameWithoutExtension($Target))) }
    catch { Write-HostTimestamp "Could not extract the servicing stack from $(Split-Path -Leaf $Target): $($_.Exception.Message)" -ForegroundColor Yellow }
    if ($Stack) {
        Write-HostTimestamp "$(Split-Path -Leaf $Target) carries servicing stack update $($Stack.Name), which is applied to each image before the updates."
        $BundledStacks += $Stack.FullName
    }
}
for ($i = $BundledStacks.Count - 1; $i -ge 0; $i--) {
    $UpdateGroups.Insert(0, @($BundledStacks[$i]))
    $script:ServicingStackFiles.Add($BundledStacks[$i])
}
if ($BundledStacks.Count -gt 0) { Write-Host $LineBreak }

#endregion

#region Resolve which editions to keep and which to service
$InstallImages = @(Get-WindowsImage -ImagePath $InstallWimExtracted -ErrorAction Stop)

# Which editions to KEEP in the final ISO.
#   * -KeepEditions <list>  : keep exactly what the user named (highest precedence).
#   * -KeepAllEditions      : keep every edition in the media.
#   * default               : keep Enterprise, Pro and Home on client media (whichever of them it carries),
#                             or the most upgradeable single edition on Server, to speed up servicing and
#                             shrink the ISO.
$KeepIndexes = @($InstallImages.ImageIndex)
if ($script:EsdPreTrimmed) {
    # The ESD conversion already exported only the editions to keep, and dropping editions renumbers the
    # indexes, so re-resolving the same tokens against this WIM would not line up.
    Write-HostTimestamp "Keeping the $($InstallImages.Count) edition(s) exported from install.esd: $(($InstallImages.ImageName) -join ', ')" -ForegroundColor Cyan
    Write-Host $LineBreak
}
elseif ($KeepEditions -and $KeepEditions.Count -gt 0) {
    $KeepUnmatched = $null
    $KeepIndexes = @(Resolve-EditionIndexes -Images $InstallImages -Tokens $KeepEditions -Unmatched ([ref]$KeepUnmatched))
    if ($KeepIndexes.Count -eq 0) {
        # None of several values matching nothing is almost always a typo in the whole list, not a
        # deliberate "keep nothing", so fall back to every edition rather than a hard exit.
        Write-HostTimestamp "None of these -KeepEditions values matched any edition: $($KeepEditions -join ', '). Keeping all $($InstallImages.Count) editions instead." -ForegroundColor Yellow
        Write-HostTimestamp 'Available editions:' -ForegroundColor Yellow
        $InstallImages | ForEach-Object { Write-HostLog "    [$($_.ImageIndex)] $($_.ImageName)" }
        $KeepIndexes = @($InstallImages.ImageIndex)
        Write-Host $LineBreak
    }
    elseif ($KeepUnmatched -and $KeepUnmatched.Count -gt 0) {
        Write-HostTimestamp "These -KeepEditions values did not match any edition: $($KeepUnmatched -join ', ')" -ForegroundColor Red
        Write-HostTimestamp 'Available editions:' -ForegroundColor Yellow
        $InstallImages | ForEach-Object { Write-HostLog "    [$($_.ImageIndex)] $($_.ImageName)" }
        Stop-RunLogging | Out-Null
        exit 1
    }
    else {
        $KeptNames = $InstallImages | Where-Object { $KeepIndexes -contains $_.ImageIndex } | ForEach-Object { $_.ImageName }
        $DroppedNames = $InstallImages | Where-Object { $KeepIndexes -notcontains $_.ImageIndex } | ForEach-Object { $_.ImageName }
        Write-HostTimestamp "Keeping $($KeepIndexes.Count) of $($InstallImages.Count) editions: $($KeptNames -join ', ')" -ForegroundColor Cyan
        if ($DroppedNames) { Write-HostTimestamp "Removing from the ISO: $($DroppedNames -join ', ')" -ForegroundColor Yellow }
        Write-Host $LineBreak
    }
}
elseif ($KeepAllEditions) {
    Write-HostTimestamp "Keeping all $($InstallImages.Count) editions (-KeepAllEditions):" -ForegroundColor Cyan
    $InstallImages | ForEach-Object { Write-HostLog "    [$($_.ImageIndex)] $($_.ImageName)" }
    Write-Host $LineBreak
}
elseif ($InstallImages.Count -gt 1) {
    $KeepIndexes = @(Select-DefaultEditions -Images $InstallImages -ServerMedia:$script:EffectiveServer)
    $KeptNames = $InstallImages | Where-Object { $KeepIndexes -contains [int]$_.ImageIndex } | ForEach-Object { $_.ImageName }
    $DroppedNames = $InstallImages | Where-Object { $KeepIndexes -notcontains [int]$_.ImageIndex } | ForEach-Object { $_.ImageName }
    $EditionRule = if ($script:EffectiveServer) { 'the most upgradeable edition' } elseif ($KeepIndexes.Count -gt 1) { 'the Enterprise, Pro and Home editions the media carries' } else { 'one edition' }
    Write-HostTimestamp "Keeping only $EditionRule to speed up the build: $($KeptNames -join ', '). Use -KeepAllEditions to keep them all, or -KeepEditions to choose." -ForegroundColor Cyan
    if ($script:EffectiveServer) { Write-HostTimestamp '  Standard can be upgraded to Datacenter in place with DISM /Set-Edition, but Datacenter can never be downgraded, so Standard is the safer edition to ship.' }
    if ($DroppedNames) { Write-HostTimestamp "Removing from the ISO: $($DroppedNames -join ', ')" -ForegroundColor Yellow }
    Write-Host $LineBreak
}
$TrimNeeded = ($KeepIndexes.Count -lt $InstallImages.Count)

# Which of the kept editions to actually service (apply updates to). -Edition narrows this further.
# Index numbers cannot be honoured after an ESD pre-trim renumbered them, so everything kept is serviced.
if ($Edition -eq 'All' -or ($script:EsdPreTrimmed -and $Edition -match '^\d+$')) {
    $ServiceIndexes = $KeepIndexes
}
else {
    $EdUnmatched = $null
    $EdIndexes = @(Resolve-EditionIndexes -Images $InstallImages -Tokens @($Edition) -Unmatched ([ref]$EdUnmatched))
    if ($EdIndexes.Count -eq 0) {
        Write-HostTimestamp "Edition '$Edition' was not found in the image. Available editions:" -ForegroundColor Red
        $InstallImages | ForEach-Object { Write-HostLog "    [$($_.ImageIndex)] $($_.ImageName)" }
        Stop-RunLogging | Out-Null
        exit 1
    }
    # Only service editions we are keeping in the final ISO.
    $ServiceIndexes = @($EdIndexes | Where-Object { $KeepIndexes -contains $_ })
}

# Any edition that ships in the ISO but is not serviced installs at the ORIGINAL patch level, so warn.
$UnservicedKept = @($KeepIndexes | Where-Object { $ServiceIndexes -notcontains $_ })
if ($UnservicedKept.Count -gt 0 -and -not $SkipUpdates) {
    $UnservicedNames = $InstallImages | Where-Object { $UnservicedKept -contains [int]$_.ImageIndex } | ForEach-Object { $_.ImageName }
    Write-HostTimestamp "Warning: these editions stay in the ISO but will NOT be updated, so installing them gives an unpatched Windows: $($UnservicedNames -join ', ')" -ForegroundColor Yellow
    Write-HostTimestamp '  Drop -Edition (or add them to -KeepEditions) so every edition left in the ISO is serviced.' -ForegroundColor Yellow
    Write-Host $LineBreak
}

#endregion

#region Service the images
# Drivers alone are reason enough to mount everything, so this runs with no updates to apply too.
if ($UpdateGroups.Count -gt 0 -or $script:DriverInfFiles.Count -gt 0) {
    # Tracks editions whose update set failed to apply, so we can warn loudly at the end.
    $script:ServicingFailures = 0
    # Start from a clean mount directory, discarding any stale mount a previous crashed run left behind.
    Reset-MountDirectory -Path $MountDir -ImagePath $InstallWimExtracted

    # 1) Service install.wim (each targeted edition).
    foreach ($Index in $ServiceIndexes) {
        $EditionName = ($InstallImages | Where-Object { $_.ImageIndex -eq $Index }).ImageName
        Invoke-Task -Description "Servicing install.wim index $Index ($EditionName)..." -ScriptBlock {
            try {
                Reset-MountDirectory -Path $MountDir -ImagePath $InstallWimExtracted
                Write-HostTimestamp '    Mounting the image...'
                Mount-WindowsImage -ImagePath $InstallWimExtracted -Index $Index -Path $MountDir -ErrorAction Stop | Out-Null

                # Per Microsoft, the recovery image inside this edition gets the servicing stack and then the Safe OS
                # Dynamic Update, so with no Safe OS package there is nothing to mount for.
                $WinReWim = Join-Path $MountDir 'Windows\System32\Recovery\winre.wim'
                $WinReLabel = "winre.wim (inside index $Index, $EditionName)"
                $WinReSizeLabel = "winre.wim (index $Index)"
                $WinReVersionLabel = "[$Index] $EditionName"
                # Read from the WIM header, so which recovery environment this edition carries is on record
                # even when -SkipWinRE means nothing is going to be done about it.
                $WinReBefore = Get-WinReVersion -WinReWim $WinReWim
                if ($WinReBefore) {
                    Add-WinReVersionSample -Label $WinReVersionLabel -Version $WinReBefore.Version
                    Write-HostTimestamp "    The recovery image is at $($WinReBefore.Version)."
                }

                if (-not $SkipWinRE -and $SafeOsGroup) {
                    if (-not (Test-Path -LiteralPath $WinReWim)) {
                        Write-HostTimestamp '    This edition carries no winre.wim, so there is no recovery image to service.'
                    }
                    elseif (-not $ReapplyUpdates -and (Test-WinReAlreadyCurrent -WinReWim $WinReWim -KbNumber $script:SafeOsKb -Version $WinReBefore)) {
                        Add-ServicingResult -Image $WinReLabel -Package "KB$($script:SafeOsKb)" -Result 'Skipped' -Detail 'Already at the build this Safe OS Dynamic Update delivers'
                    }
                    else {
                        Add-WimSizeSample -Label $WinReSizeLabel -Path $WinReWim
                        # Seconds spent here buy skipping a whole mount, /ResetBase and re-export below.
                        $WinReSourceHash = Get-Sha256 -Path $WinReWim
                        if (Copy-CachedWinReImage -WinReWim $WinReWim -SourceHash $WinReSourceHash) {
                            Write-HostTimestamp '    This edition ships the recovery image an earlier one was serviced from, so the serviced copy goes straight in.' -ForegroundColor Green
                            Add-ServicingResult -Image $WinReLabel -Package "KB$($script:SafeOsKb)" -Result 'Applied' -Detail 'Reused the recovery image serviced for an earlier edition'
                            Add-WimSizeSample -Label $WinReSizeLabel -Path $WinReWim
                            $WinReAfter = Get-WinReVersion -WinReWim $WinReWim
                            if ($WinReAfter) { Add-WinReVersionSample -Label $WinReVersionLabel -Version $WinReAfter.Version }
                        }
                        else {
                            $WinReMount = Join-Path $WorkRoot 'WinREMount'
                            Reset-MountDirectory -Path $WinReMount -ImagePath $WinReWim
                            try {
                                Set-ItemProperty -LiteralPath $WinReWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
                                Write-HostTimestamp '    Servicing the recovery image (winre.wim)...'
                                Mount-WindowsImage -ImagePath $WinReWim -Index 1 -Path $WinReMount -ErrorAction Stop | Out-Null
                                $script:ImageUnserviceable = $false
                                # Microsoft's step 1 for WinRE: bring its servicing stack up to the LCU's before the Safe OS
                                # update, which can expect it. Not fatal on its own, since the Safe OS update still gets a turn.
                                $StackGroups = @($UpdateGroups | Where-Object { $script:ServicingStackFiles.Contains("$(@($_)[-1])") })
                                if ($StackGroups.Count -gt 0) {
                                    # Windows 10 and Server up to 2022 pack the stack as its own file, which is quick to apply.
                                    foreach ($Group in $StackGroups) {
                                        $script:WinReStackPackages.Add((Split-Path -Leaf "$(@($Group)[-1])"))
                                        Add-UpdateGroup -MountDir $WinReMount -Group $Group -Label 'servicing stack update' -ImageLabel $WinReLabel | Out-Null
                                        if ($script:ImageUnserviceable) { break }
                                    }
                                }
                                elseif ($script:Lcu) {
                                    # From 24H2 and Server 2025 there is no separate stack file to pull out, so this does what
                                    # Microsoft's procedure does: add the whole combined update, with its checkpoints staged beside
                                    # it. Only the stack is applicable to WinRE, and DISM usually ends with 0x8007007E, which
                                    # Microsoft documents as a known result that is safe to ignore.
                                    Write-HostTimestamp '      This update carries no separate servicing stack file, so the cumulative update goes in to bring the recovery image''s servicing stack forward, as Microsoft''s procedure does.'
                                    $script:WinReStackPackages.Add((Split-Path -Leaf "$(@($script:Lcu)[-1])"))
                                    Add-UpdateGroup -MountDir $WinReMount -Group @($script:Lcu) -Label 'cumulative update (for the servicing stack)' -ImageLabel $WinReLabel -AcceptErrorCode '0x8007007E' -AcceptedDetail 'Servicing stack brought forward. DISM ended with 0x8007007E, a known result Microsoft says to ignore' | Out-Null
                                }
                                if ($script:ImageUnserviceable) {
                                    # Recorded here because the Safe OS update never gets a turn, and its result is what the build record reports.
                                    Add-ServicingResult -Image $WinReLabel -Package 'Safe OS Dynamic Update' -Result 'Failed' -Detail 'Not attempted: the servicing stack update left the recovery image unserviceable'
                                    throw 'DISM reports the recovery image can no longer be serviced, so it was discarded'
                                }
                                Add-UpdateGroup -MountDir $WinReMount -Group $SafeOsGroup -Label 'Safe OS Dynamic Update' -ImageLabel $WinReLabel | Out-Null
                                if ($script:ImageUnserviceable) { throw 'DISM reports the recovery image can no longer be serviced, so it was discarded' }
                                Write-HostTimestamp '      Cleaning up the recovery image component store (/StartComponentCleanup /ResetBase)...'
                                Invoke-Dism -ArgumentList "/Image:$WinReMount", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' | Out-Null
                                Remove-ImageResidue -MountDir $WinReMount
                                Save-MountedImage -Path $WinReMount
                                Optimize-WinReImage -WinReWim $WinReWim -ImageLabel $WinReLabel
                                # Read before the edition is committed, since this file only exists while it is mounted.
                                Add-WimSizeSample -Label $WinReSizeLabel -Path $WinReWim
                                $WinReAfter = Get-WinReVersion -WinReWim $WinReWim
                                if ($WinReAfter) {
                                    Add-WinReVersionSample -Label $WinReVersionLabel -Version $WinReAfter.Version
                                    Write-HostTimestamp "      The recovery image is now at $($WinReAfter.Version)." -ForegroundColor Green
                                }
                                Save-ServicedWinReImage -WinReWim $WinReWim -SourceHash $WinReSourceHash
                            }
                            catch {
                                # Deliberately not fatal. A recovery image that will not service must never cost
                                # the user the ISO, so the edition keeps the winre.wim it shipped with.
                                Write-HostTimestamp "      WinRE servicing failed: $($_.Exception.Message). This edition keeps the recovery image it shipped with." -ForegroundColor Yellow
                                # Add-UpdateGroup has already recorded the package that broke it.
                                if (-not $script:ImageUnserviceable) { Add-ServicingResult -Image $WinReLabel -Package 'Safe OS Dynamic Update' -Result 'Failed' -Detail $_.Exception.Message }
                                Dismount-ImageDiscard -Path $WinReMount | Out-Null
                            }
                        }
                    }
                }

                Write-HostTimestamp '    Applying updates to install.wim...'
                $script:InstallApplyOk = $true
                $script:ImageUnserviceable = $false
                $InstallLabel = "install.wim index $Index ($EditionName)"
                foreach ($Group in $UpdateGroups) {
                    # A servicing stack that will not go in is not the update missing, and the update's own
                    # 0x800F0823 handling still gets a turn.
                    $IsStack = $script:ServicingStackFiles.Contains("$(@($Group)[-1])")
                    $GroupLabel = if ($IsStack) { 'servicing stack update' } else { 'update package' }
                    if (-not (Add-UpdateGroup -MountDir $MountDir -Group $Group -Label $GroupLabel -ImageLabel $InstallLabel) -and -not $IsStack) { $script:InstallApplyOk = $false }
                    if ($script:ImageUnserviceable) { break }
                }
                # Committing would ship an image DISM has said is broken, which is worse than an unpatched one.
                if ($script:ImageUnserviceable) {
                    $script:ServicingFailures++
                    Write-HostTimestamp "    DISM left index $Index ($EditionName) unserviceable, so it is being discarded. This edition ships exactly as the source media had it, with no updates or drivers added." -ForegroundColor Yellow
                    Dismount-ImageDiscard -Path $MountDir | Out-Null
                    Set-ServicingResultDiscarded -Image @($InstallLabel, $WinReLabel)
                    if ($WinReBefore) { Add-WinReVersionSample -Label $WinReVersionLabel -Version $WinReBefore.Version }
                    $OriginalBuild = "$ImageVersionText$(if ($FeatureName) { " ($FeatureName)" })"
                    $script:EditionBuilds.Add([ordered]@{ Index = [int]$Index; Edition = "$EditionName"; Build = $OriginalBuild })
                    if (-not $script:FinalBuildString) { $script:FinalBuildString = $OriginalBuild }
                    return
                }
                if (-not $script:InstallApplyOk) {
                    $script:ServicingFailures++
                    Write-HostTimestamp "    Note: the cumulative update didn't apply to index $Index ($EditionName), so this edition kept its original patch level. The ISO will still build." -ForegroundColor DarkYellow
                }

                # After the updates, so a driver is never superseded by an inbox one the cumulative update brings in.
                Add-ImageDrivers -MountDir $MountDir -InfFiles $script:DriverInfFiles -ImageLabel "install.wim index $Index ($EditionName)" | Out-Null

                if ($UpdateGroups.Count -gt 0) {
                    Write-HostTimestamp '    Cleaning up the component store (/StartComponentCleanup /ResetBase)...'
                    # ResetBase permanently removes superseded components, shrinking the image. This is slow.
                    Invoke-Dism -ArgumentList "/Image:$MountDir", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' | Out-Null
                }

                Remove-ImageResidue -MountDir $MountDir

                # Grabbed here because the image is already mounted, since mounting the finished image later
                # just to read this one value costs several minutes.
                $EditionBuild = Get-MountedImageBuild -MountPath $MountDir
                if ($EditionBuild) { $script:EditionBuilds.Add([ordered]@{ Index = [int]$Index; Edition = "$EditionName"; Build = $EditionBuild }) }
                if (-not $script:FinalBuildString) { $script:FinalBuildString = $EditionBuild }
                if (-not $script:FinalImageLocale) { $script:FinalImageLocale = Get-MountedImageLocale -MountPath $MountDir }

                Write-HostTimestamp '    Committing and unmounting...'
                Save-MountedImage -Path $MountDir
                Write-HostTimestamp "    Index $Index done." -ForegroundColor Green
            }
            catch {
                Write-HostTimestamp "    Servicing index $Index failed: $($_.Exception.Message)" -ForegroundColor Red
                Dismount-ImageDiscard -Path $MountDir | Out-Null
            }
        }
    }

    # 2) Apply the Setup Dynamic Update to the media's sources folder. This refreshes the loose Windows
    # Setup binaries, the compatibility database and replacement component manifests. Step 3 then brings the
    # Setup engine up to the serviced boot.wim's build, setup.exe and setuphost.exe included, after Microsoft's
    # documented order.
    if ($script:SetupDu) {
        Invoke-Task -Description 'Applying the Setup Dynamic Update to the media sources folder...' -ScriptBlock {
            $MediaSources = Join-Path $ExtractDir 'sources'
            Get-ChildItem -LiteralPath $MediaSources -File -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.IsReadOnly } |
                ForEach-Object { $_.IsReadOnly = $false }
            foreach ($Cab in $script:SetupDu) {
                & "$env:SystemRoot\System32\expand.exe" $Cab '-F:*' $MediaSources | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Write-HostTimestamp "  expand.exe returned $LASTEXITCODE for $(Split-Path -Leaf $Cab), so the media Setup files were not fully refreshed." -ForegroundColor Yellow
                    Add-ServicingResult -Image 'media sources folder' -Package (Split-Path -Leaf $Cab) -Result 'Failed' -Detail "expand.exe returned $LASTEXITCODE"
                }
                else {
                    Write-HostTimestamp "  Applied $(Split-Path -Leaf $Cab) to sources\." -ForegroundColor Green
                    Add-ServicingResult -Image 'media sources folder' -Package (Split-Path -Leaf $Cab) -Result 'Applied' -Detail 'Setup Dynamic Update'
                }
            }
        }
    }

    # 3) Service boot.wim (Windows Setup / WinPE). Index 2 is the Setup environment, index 1 is WinPE.
    if (Test-Path -LiteralPath $BootWim) {
        Set-ItemProperty -LiteralPath $BootWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
        # Staging folder for the serviced Setup/boot-manager binaries pulled out of boot.wim index 2.
        $SetupStage = Join-Path -Path $WorkRoot -ChildPath 'SetupFiles'
        if (Test-Path -LiteralPath $SetupStage) { Remove-Item -LiteralPath $SetupStage -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $SetupStage -Force -ErrorAction SilentlyContinue | Out-Null
        $BootImages = Get-WindowsImage -ImagePath $BootWim -ErrorAction SilentlyContinue
        $DotNetFiles = @(@($script:DotNet) | Where-Object { $_ } | ForEach-Object { "$_" })
        foreach ($BootImg in $BootImages) {
            Invoke-Task -Description "Servicing boot.wim index $($BootImg.ImageIndex) ($($BootImg.ImageName))..." -ScriptBlock {
                try {
                    Reset-MountDirectory -Path $MountDir -ImagePath $BootWim
                    Mount-WindowsImage -ImagePath $BootWim -Index $BootImg.ImageIndex -Path $MountDir -ErrorAction Stop | Out-Null
                    $BootLabel = "boot.wim index $($BootImg.ImageIndex) ($($BootImg.ImageName))"
                    $script:ImageUnserviceable = $false
                    foreach ($Group in $UpdateGroups) {
                        # WinPE has no .NET Framework, so Microsoft gives it only the servicing stack and the LCU.
                        if ($DotNetFiles -contains "$(@($Group)[-1])") { continue }
                        $GroupLabel = if ($script:ServicingStackFiles.Contains("$(@($Group)[-1])")) { 'servicing stack update' } else { 'update package' }
                        Add-UpdateGroup -MountDir $MountDir -Group $Group -Label $GroupLabel -ImageLabel $BootLabel | Out-Null
                        if ($script:ImageUnserviceable) { break }
                    }
                    # The media's loose Setup files are only replaced from index 2 when it was saved, so a discarded
                    # index 2 leaves them matching the boot.wim that ships.
                    if ($script:ImageUnserviceable) {
                        $script:ServicingFailures++
                        Write-HostTimestamp "    DISM left $BootLabel unserviceable, so it is being discarded and ships as the source media had it." -ForegroundColor Yellow
                        Dismount-ImageDiscard -Path $MountDir | Out-Null
                        Set-ServicingResultDiscarded -Image @($BootLabel)
                        return
                    }
                    # Only index 2 needs the drivers: that is the image Setup boots into, and it has to see
                    # the disk and the network card. Index 1 is loaded into a RAM disk and never installs.
                    if ([int]$BootImg.ImageIndex -eq 2) {
                        Add-ImageDrivers -MountDir $MountDir -InfFiles $script:DriverInfFiles -ImageLabel "boot.wim index 2 ($($BootImg.ImageName))" | Out-Null
                    }
                    # Without /ResetBase, as boot.wim has always been cleaned here, although Microsoft's sample uses it on
                    # WinPE. The re-export below still takes back most of the space.
                    if ($UpdateGroups.Count -gt 0) { Invoke-Dism -ArgumentList "/Image:$MountDir", '/Cleanup-Image', '/StartComponentCleanup' | Out-Null }
                    Remove-ImageResidue -MountDir $MountDir

                    # Index 2 is the Windows Setup image. The cumulative update raises the version of the
                    # Setup and boot-manager binaries INSIDE this image, so the copies sitting loose on the
                    # media must be replaced with them. If they don't match, Windows Setup fails when it is
                    # launched from the media (e.g. "A media driver your computer needs is missing").
                    if ([int]$BootImg.ImageIndex -eq 2) {
                        Write-HostTimestamp '    Saving the serviced Setup and boot manager files for the media...'
                        $Grab = @(
                            @{ From = 'sources\setup.exe';                To = 'setup.exe';     Required = $true }
                            @{ From = 'sources\setuphost.exe';            To = 'setuphost.exe'; Required = $false } # Windows 11 24H2+
                            @{ From = 'Windows\boot\efi\bootmgfw.efi';    To = 'bootmgfw.efi';  Required = $false }
                            @{ From = 'Windows\boot\efi\bootmgr.efi';     To = 'bootmgr.efi';   Required = $false }
                            @{ From = 'Windows\boot\efi\boot.stl';        To = 'boot.stl';      Required = $false }
                        )
                        foreach ($Item in $Grab) {
                            $Src = Join-Path $MountDir $Item.From
                            if (Test-Path -LiteralPath $Src) {
                                Copy-Item -LiteralPath $Src -Destination (Join-Path $SetupStage $Item.To) -Force -ErrorAction SilentlyContinue
                            }
                            elseif ($Item.Required) {
                                Write-HostTimestamp "      $($Item.From) was not found in boot.wim index 2." -ForegroundColor Yellow
                            }
                        }
                        # The whole Setup engine as well, not just setup.exe and setuphost.exe, so the media's copy can be
                        # brought to the same build (see Sync-SetupEngine).
                        $EngineSource = Join-Path $MountDir 'sources'
                        if (Test-Path -LiteralPath $EngineSource) {
                            Copy-Item -LiteralPath $EngineSource -Destination (Join-Path $SetupStage 'sources') -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }

                    Save-MountedImage -Path $MountDir
                    Write-HostTimestamp "    boot.wim index $($BootImg.ImageIndex) done." -ForegroundColor Green
                }
                catch {
                    Write-HostTimestamp "    Servicing boot.wim index $($BootImg.ImageIndex) failed: $($_.Exception.Message)" -ForegroundColor Yellow
                    Dismount-ImageDiscard -Path $MountDir | Out-Null
                }
            }
        }

        # Servicing inflates boot.wim and nothing else reclaims that space, so re-export it.
        if ($BootImages) {
            Invoke-Task -Description 'Re-exporting boot.wim to shrink it...' -ScriptBlock {
                if (-not (Test-RoomForExport -SourceImage $BootWim -Label 'boot.wim')) { return }
                # Staged outside the media folder so a failed export can never be baked into the ISO.
                $TempBoot = Join-Path -Path $WorkRoot -ChildPath 'boot_new.wim'
                try {
                    if (Test-Path -LiteralPath $TempBoot) { Remove-Item -LiteralPath $TempBoot -Force -ErrorAction SilentlyContinue }
                    $BeforeMB = (Get-Item -LiteralPath $BootWim).Length / 1MB
                    foreach ($Img in ($BootImages | Sort-Object ImageIndex)) {
                        # Index 2 (Windows Setup) carries the WIM's bootable flag, and without -Setbootable the ISO will not boot.
                        $Boot = ([int]$Img.ImageIndex -eq 2)
                        Write-HostTimestamp "  Exporting index $($Img.ImageIndex) ($($Img.ImageName))$(if ($Boot) { ' [bootable]' }) ..."
                        Export-WimImage -SourceImagePath $BootWim -SourceIndex $Img.ImageIndex -DestinationImagePath $TempBoot -CompressionType $WimCompression -Setbootable:$Boot
                    }
                    Set-ItemProperty -LiteralPath $BootWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $BootWim -Force -ErrorAction Stop
                    Move-Item -LiteralPath $TempBoot -Destination $BootWim -Force -ErrorAction Stop
                    $AfterMB = (Get-Item -LiteralPath $BootWim).Length / 1MB
                    Write-HostTimestamp ('  boot.wim: {0:N0} MB -> {1:N0} MB (saved {2:N0} MB).' -f $BeforeMB, $AfterMB, ($BeforeMB - $AfterMB)) -ForegroundColor Green
                }
                catch {
                    Write-HostTimestamp "  Re-export failed: $($_.Exception.Message). The serviced boot.wim is used as-is." -ForegroundColor Yellow
                    Remove-Item -LiteralPath $TempBoot -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # Sampled here rather than inside the re-export, so a boot.wim that was serviced but could not be
        # re-exported still reports the size it is actually shipping at.
        Add-WimSizeSample -Label 'boot.wim' -Path $BootWim

        # Push the serviced binaries onto the media so their versions match the serviced boot.wim.
        Invoke-Task -Description 'Updating the media Setup and boot manager files to match the serviced boot.wim...' -ScriptBlock {
            $StagedSetup = Join-Path $SetupStage 'setup.exe'
            if (-not (Test-Path -LiteralPath $StagedSetup)) {
                Write-HostTimestamp '  No serviced Setup files were captured, so the media files are left as they are.' -ForegroundColor Yellow
                return
            }
            $MediaSources = Join-Path $ExtractDir 'sources'
            # Setup checks two things against sources\setuphost.exe. Started from boot.wim, it wants the media's Setup
            # files to be its own build, or it reports "A media driver your computer needs is missing". After it
            # copies sources\ to the target disk, it runs setuphost.exe there against the engine DLLs beside it, which
            # must be the same build, or it fails with a bare "Windows 11 installation has failed". A Setup DU from the
            # LCU's month satisfies both. When Microsoft skips a month the newest DU is older than boot.wim, so every
            # engine file boot.wim has a newer copy of is brought up to it, not just setup.exe and setuphost.exe.
            $Synced = @(Sync-SetupEngine -From (Join-Path $SetupStage 'sources') -To $MediaSources)
            if ($Synced.Count -gt 0) {
                $Build = (Get-Item -LiteralPath (Join-Path $SetupStage 'setup.exe')).VersionInfo.FileVersionRaw
                Write-HostTimestamp "  Brought $($Synced.Count) Setup file(s) in sources\ up to boot.wim's build, $Build." -ForegroundColor Green
                Write-CMTraceLog -Message "Setup files replaced from boot.wim: $($Synced -join ', ')"
                Add-ServicingResult -Image 'media sources folder' -Package "$($Synced.Count) Setup file(s) from boot.wim" -Result 'Applied' -Detail "Brought up to $Build"
            }
            else {
                Write-HostTimestamp "  The Setup files in sources\ are already at boot.wim's build."
            }
            $HostFile = Join-Path $MediaSources 'setuphost.exe'
            $EngineDll = Join-Path $MediaSources 'SetupCore.dll'
            if ((Test-Path -LiteralPath $HostFile) -and (Test-Path -LiteralPath $EngineDll)) {
                $HostVersion = (Get-Item -LiteralPath $HostFile).VersionInfo.FileVersionRaw
                $EngineVersion = (Get-Item -LiteralPath $EngineDll).VersionInfo.FileVersionRaw
                if (-not (Test-SetupHostFitsEngine -SetupHost $HostVersion -Engine $EngineVersion)) {
                    Write-HostTimestamp "  sources\setuphost.exe ($HostVersion) and SetupCore.dll ($EngineVersion) are still different builds, so Windows Setup started from this media may fail." -ForegroundColor Yellow
                }
            }

            # The media's boot managers live under several names (bootmgfw.efi, bootx64.efi, ...), each of
            # them the same binary, so every copy is refreshed from the serviced one.
            $StagedMgfw = Join-Path $SetupStage 'bootmgfw.efi'
            $StagedMgr  = Join-Path $SetupStage 'bootmgr.efi'
            foreach ($File in (Get-ChildItem -LiteralPath $ExtractDir -Force -Recurse -Filter 'b*.efi' -ErrorAction SilentlyContinue)) {
                $Source = switch -Regex ($File.Name) {
                    '^(bootmgfw|bootx64|bootia32|bootaa64)\.efi$' { $StagedMgfw }
                    '^bootmgr\.efi$' { $StagedMgr }
                    default { $null }
                }
                if ($Source -and (Test-Path -LiteralPath $Source)) {
                    Set-ItemProperty -LiteralPath $File.FullName -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
                    Copy-Item -LiteralPath $Source -Destination $File.FullName -Force -ErrorAction SilentlyContinue
                    Write-HostTimestamp "  Replaced $($File.FullName.Substring($ExtractDir.Length).TrimStart('\'))." -ForegroundColor Green
                }
            }

            $StagedStl = Join-Path $SetupStage 'boot.stl'
            if (Test-Path -LiteralPath $StagedStl) {
                $StlDest = Join-Path $ExtractDir 'efi\microsoft\boot\boot.stl'
                if (Test-Path -LiteralPath $StlDest) { Set-ItemProperty -LiteralPath $StlDest -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue }
                Copy-Item -LiteralPath $StagedStl -Destination $StlDest -Force -ErrorAction SilentlyContinue
            }
        }
        Remove-Item -LiteralPath $SetupStage -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 4) Re-export install.wim below (outside this block) to reclaim the space freed by the cleanup.
    Remove-Item -LiteralPath $WinReCacheDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-DirectoryForce -Path $MountDir | Out-Null
}

#endregion

#region Capture the recovery image (-RecoveryIsoPath)
# Read back out of install.wim rather than caught mid-servicing, so a run that serviced nothing still has
# one. Done before the re-export, because -CompressEsd turns install.wim into an .esd DISM cannot mount.
$script:RecoveryWinRe = $null
if ($RecoveryIsoPath) {
    Invoke-Task -Description 'Copying the recovery image out of install.wim for the recovery ISO...' -ScriptBlock {
        # A serviced edition carries the serviced recovery image, so one of those is preferred.
        $RecoveryIndex = [int](@($ServiceIndexes) + @($KeepIndexes))[0]
        $Staged = Join-Path -Path $RecoveryMediaDir -ChildPath 'winre.wim'
        try {
            New-Item -ItemType Directory -Path $RecoveryMediaDir -Force -ErrorAction Stop | Out-Null
            Reset-MountDirectory -Path $MountDir -ImagePath $InstallWimExtracted
            Mount-WindowsImage -ImagePath $InstallWimExtracted -Index $RecoveryIndex -Path $MountDir -ReadOnly -ErrorAction Stop | Out-Null
            $Source = Join-Path -Path $MountDir -ChildPath 'Windows\System32\Recovery\winre.wim'
            if (-not (Test-Path -LiteralPath $Source)) {
                Write-HostTimestamp "  Index $RecoveryIndex carries no winre.wim, so there is no recovery image to build an ISO from." -ForegroundColor Yellow
                return
            }
            Copy-Item -LiteralPath $Source -Destination $Staged -Force -ErrorAction Stop
            $script:RecoveryWinRe = $Staged
            $Re = Get-WinReVersion -WinReWim $Staged
            Write-HostTimestamp "  Took the recovery image$(if ($Re) { " ($($Re.Version))" }) from index $RecoveryIndex." -ForegroundColor Green
        }
        catch {
            Write-HostTimestamp "  The recovery image could not be copied out: $($_.Exception.Message). The recovery ISO will be skipped." -ForegroundColor Yellow
        }
        finally {
            Dismount-ImageDiscard -Path $MountDir | Out-Null
            # Removing a folder DISM still tracks as mounted is what orphans a mount, so only an empty one goes.
            if (-not (Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.TrimEnd('\') -ieq $MountDir.TrimEnd('\') })) {
                Remove-Item -LiteralPath $MountDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

#endregion

#region Re-export install.wim (shrink after servicing and/or drop editions with -KeepEditions)
# Exporting only the kept indexes both reclaims the space freed by the component cleanup AND physically
# removes any editions the user chose not to keep. Runs when updates were applied or when trimming.
# Tracks what Setup will actually read, since -CompressEsd replaces install.wim with install.esd.
$FinalInstallImage = $InstallWimExtracted
if (($UpdateGroups.Count -gt 0) -or $TrimNeeded -or $CompressEsd) {
    $ExportDesc = if ($CompressEsd) { 'Exporting the image as install.esd (recovery compression - this is slow)...' }
                  elseif ($TrimNeeded) { 'Rebuilding install.wim with only the kept edition(s) and shrinking it...' }
                  else { 'Re-exporting install.wim to shrink it...' }
    Invoke-Task -Description $ExportDesc -ScriptBlock {
        if (-not (Test-RoomForExport -SourceImage $InstallWimExtracted -Label 'install image')) { return }
        $TempName    = if ($CompressEsd) { 'install_new.esd' } else { 'install_new.wim' }
        $FinalName   = if ($CompressEsd) { 'install.esd' } else { 'install.wim' }
        $Compression = if ($CompressEsd) { 'Recovery' } else { $WimCompression }
        $Temp = Join-Path $ExtractDir "sources\$TempName"
        $Dest = Join-Path $ExtractDir "sources\$FinalName"
        try {
            if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue }
            $BeforeMB = (Get-Item -LiteralPath $InstallWimExtracted).Length / 1MB
            # Export in the order the indexes were chosen, which is ascending for -KeepEditions and
            # highest-edition-first for the default.
            foreach ($Index in $KeepIndexes) {
                $Name = ($InstallImages | Where-Object { $_.ImageIndex -eq $Index }).ImageName
                Write-HostTimestamp "  Exporting [$Index] $Name ..."
                Export-WimImage -SourceImagePath $InstallWimExtracted -DestinationImagePath $Temp -CompressionType $Compression -SourceIndex $Index
            }
            Remove-Item -LiteralPath $InstallWimExtracted -Force -ErrorAction Stop
            Move-Item -LiteralPath $Temp -Destination $Dest -Force -ErrorAction Stop
            $script:FinalInstallImage = $Dest
            $AfterMB = (Get-Item -LiteralPath $Dest).Length / 1MB
            Write-HostTimestamp ('  {0}: {1:N0} MB -> {2:N0} MB (saved {3:N0} MB).' -f $FinalName, $BeforeMB, $AfterMB, ($BeforeMB - $AfterMB)) -ForegroundColor Green
            if ($CompressEsd -and $AfterMB -ge 4096) {
                Write-HostTimestamp '  Still over 4 GB, so a FAT32 USB stick will need the image split. Consider -KeepEditions to drop more editions.' -ForegroundColor DarkYellow
            }
        }
        catch {
            Write-HostTimestamp "  Export failed: $($_.Exception.Message). The original serviced install.wim will be used as-is." -ForegroundColor Yellow
            Remove-Item -LiteralPath $Temp -Force -ErrorAction SilentlyContinue
        }
    }
}

# Reads $FinalInstallImage rather than install.wim, so -CompressEsd is measured against what ships.
Add-WimSizeSample -Label 'install.wim' -Path $FinalInstallImage

#endregion

#region Add the unattended answer file to the media
# Windows Setup implicitly reads \autounattend.xml from the root of read-only boot media during the
# windowsPE pass, so no Setup switches are needed when the ISO is booted.
if ($ResolvedUnattend) {
    Invoke-Task -Description 'Adding the unattended answer file to the media...' -ScriptBlock {
        $UnattendDest = Join-Path $ExtractDir 'autounattend.xml'
        if (Test-Path -LiteralPath $UnattendDest) { Set-ItemProperty -LiteralPath $UnattendDest -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue }
        Copy-Item -LiteralPath $ResolvedUnattend -Destination $UnattendDest -Force -ErrorAction Stop
        Write-HostTimestamp '  Added autounattend.xml to the root of the media.' -ForegroundColor Green
        if (($TrimNeeded -or $script:EsdPreTrimmed) -and $UnattendText -match '(?i)/IMAGE/INDEX') {
            Write-HostTimestamp '  Warning: the answer file selects the edition by /IMAGE/INDEX, but install.wim was renumbered when the other editions were removed. Switch it to /IMAGE/NAME, or use -KeepAllEditions, if Setup cannot find the edition.' -ForegroundColor Yellow
        }
    }
}

#endregion

#region Copy the extra files onto the media (-ExtraFilesPath)
# Last of the content steps, so anything here deliberately wins over the media's own copy and over the
# answer file -UnattendPath just placed.
if ($ResolvedExtraFiles) {
    Invoke-Task -Description 'Copying your extra files onto the media...' -ScriptBlock {
        $Root = $ResolvedExtraFiles.TrimEnd('\')
        # Validation already hashed every file, so the copy only has to find its record and flag it.
        $ByPath = @{}
        foreach ($Record in $script:ExtraFileRecords) { $ByPath[$Record.Path.ToLowerInvariant()] = $Record }

        foreach ($Item in (Get-ChildItem -LiteralPath $Root -Recurse -Force -ErrorAction Stop)) {
            $Relative = $Item.FullName.Substring($Root.Length).TrimStart('\')
            $Dest = Join-Path -Path $ExtractDir -ChildPath $Relative
            if ($Item.PSIsContainer) {
                if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Path $Dest -Force -ErrorAction Stop | Out-Null }
                continue
            }
            $Replaced = Test-Path -LiteralPath $Dest -PathType Leaf
            if ($Replaced) {
                [void]$script:ExtraFileOverwrites.Add($Relative)
                # Files copied off the source ISO are read-only, so Copy-Item -Force alone is not enough.
                Set-ItemProperty -LiteralPath $Dest -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
            }
            Copy-Item -LiteralPath $Item.FullName -Destination $Dest -Force -ErrorAction Stop
            $script:ExtraFilesCopied++

            $Record = $ByPath["\$($Relative.ToLowerInvariant())"]
            if ($Record) { $Record['Replaced'] = $Replaced }
            $SizeKB = if ($Record) { $Record.SizeKB } else { [math]::Round($Item.Length / 1KB, 2) }
            if ($Replaced) {
                Write-HostTimestamp "    \$Relative ($SizeKB KB) REPLACED" -ForegroundColor Yellow
            }
            else {
                Write-HostTimestamp "    \$Relative ($SizeKB KB)"
            }
        }
        Write-HostTimestamp "  Copied $($script:ExtraFilesCopied) file(s) to the root of the media." -ForegroundColor Green

        if ($script:ExtraFileOverwrites.Count -eq 0) {
            Write-HostTimestamp '  Nothing the media already had was replaced.'
            return
        }

        Write-HostTimestamp "  $($script:ExtraFileOverwrites.Count) of them REPLACED a file the media already had, marked above and listed in the build record." -ForegroundColor Yellow

        # Replacing one of these throws away everything this run just spent an hour producing.
        $Serviced = @($script:ExtraFileOverwrites | Where-Object { $_ -match '(?i)^sources\\(install|boot)\.(wim|esd)$' })
        if ($Serviced.Count -gt 0) {
            Write-HostTimestamp "  WARNING: $($Serviced -join ', ') came from your folder, so the ISO ships YOUR image, not the one this run serviced. The updates and drivers applied above are not in the finished ISO." -ForegroundColor Red
        }
        $SetupFiles = @($script:ExtraFileOverwrites | Where-Object { $_ -match '(?i)^(sources\\setup(host)?\.exe|boot\\|efi\\|bootmgr)' })
        if ($SetupFiles.Count -gt 0) {
            Write-HostTimestamp '  Warning: boot or Setup files were replaced. Windows Setup fails if those do not match the version inside boot.wim, and the wrong boot sector makes the ISO unbootable.' -ForegroundColor Yellow
        }
        if ($script:ExtraFileOverwrites -contains 'autounattend.xml') {
            Write-HostTimestamp '  Note: autounattend.xml was replaced, so your folder''s copy is on the ISO rather than the one -UnattendPath supplied.' -ForegroundColor Yellow
        }
    }
    if (-not $SkipTattoo -and @($script:ExtraFileOverwrites | Where-Object { $_ -match '(?i)^WISO-Build\\' }).Count -gt 0) {
        Write-HostTimestamp '  Note: files under \WISO-Build are about to be replaced by the build record. Pass -SkipTattoo to keep yours.' -ForegroundColor Yellow
        Write-Host $LineBreak
    }
}

#endregion

#region Decide the output ISO name and volume label
# The name describes what the ISO actually contains: Win11_Pro_x64_enGB_26100.4061_20260815-1332.iso. It is
# built even when -OutputIsoPath overrides the path, because the volume label is derived from it.
$IsoLocale = if ($script:FinalImageLocale) { $script:FinalImageLocale } else { "$script:MediaLanguage" }
$DefaultIsoName = Get-DefaultIsoName -Images $InstallImages -Indexes $KeepIndexes -BuildString $script:FinalBuildString -FallbackVersion $ImageInfo.Version -Architecture $ImageArch -Locale $IsoLocale
if ($IsoNamePrefix -or $IsoNameSuffix) {
    $DefaultIsoName = "$IsoNamePrefix$([System.IO.Path]::GetFileNameWithoutExtension($DefaultIsoName))$IsoNameSuffix.iso"
}
if (-not $OutputIsoPath) {
    $OutputIsoPath = Join-Path -Path $FinishedIsoDir -ChildPath $DefaultIsoName
}
$IsoVolumeLabel = if ($VolumeLabel) { $VolumeLabel } else { Get-IsoVolumeLabel -IsoFileName $DefaultIsoName -Locale $IsoLocale }
# Make sure the destination folder exists before oscdimg writes the ISO into it.
try {
    $OutDir = Split-Path -Path $OutputIsoPath -Parent
    if ($OutDir -and -not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force -ErrorAction Stop | Out-Null }
}
catch { }
# Where oscdimg actually writes. Everything else (the stamp, the tattoo, -AutoClean, the closing summary)
# keeps quoting the real destination, so only the build and the copy know a staging file existed.
$BuildIsoPath = $OutputIsoPath
if ($OutputIsRemote) {
    $BuildIsoPath = Join-Path -Path $IsoStageDir -ChildPath (Split-Path -Leaf $OutputIsoPath)
    New-Item -ItemType Directory -Path $IsoStageDir -Force -ErrorAction SilentlyContinue | Out-Null
}

#endregion

#region Tattoo the build details onto the media (-SkipTattoo)
# Written into the extracted folder now, while oscdimg has not packaged it yet, so the finished ISO can
# answer "where did this come from and what is in it" without the build machine being around.
if (-not $SkipTattoo) {
    Invoke-Task -Description 'Writing the build record onto the media...' -ScriptBlock {
        $SourceItem = Get-Item -LiteralPath $ResolvedIso -ErrorAction SilentlyContinue
        # Source indexes, because these are the editions as the ISO shipped them. Re-exporting renumbers
        # whatever survives, which is why the kept list is by name. An install.esd was already trimmed
        # during its conversion, so its pre-trim lists are the only record of what the media carried.
        # Wrapped outside the if, which would otherwise unroll a one-edition list into a bare entry.
        $SourceEditions = @(if ($script:SourceMediaEditions.Count -gt 0) { $script:SourceMediaEditions } else { $InstallImages | ForEach-Object { [ordered]@{ Index = [int]$_.ImageIndex; Name = "$($_.ImageName)" } } })
        $KeptNames      = @($InstallImages | Where-Object { $KeepIndexes -contains [int]$_.ImageIndex } | ForEach-Object { "$($_.ImageName)" })
        $RemovedNames   = @($script:SourceMediaDropped) + @($InstallImages | Where-Object { $KeepIndexes -notcontains [int]$_.ImageIndex } | ForEach-Object { "$($_.ImageName)" })
        $UnpatchedNames = @($InstallImages | Where-Object { ($KeepIndexes -contains [int]$_.ImageIndex) -and ($ServiceIndexes -notcontains [int]$_.ImageIndex) } | ForEach-Object { "$($_.ImageName)" })
        $Failed         = @($script:TattooServicing | Where-Object { $_.Result -eq 'Failed' })
        # The servicing stack that goes in first is a step toward the Safe OS update, not an outcome of its own, so
        # only the Safe OS results decide each edition's status. They are still listed under Servicing.
        $WinReResults   = @($script:TattooServicing | Where-Object { "$($_.Image)" -like 'winre.wim*' -and -not $script:WinReStackPackages.Contains("$($_.Package)") })
        $WinReApplied   = @($WinReResults | Where-Object { $_.Result -eq 'Applied' }).Count
        $WinReFailed    = @($WinReResults | Where-Object { $_.Result -eq 'Failed' }).Count
        $WinReSkipped   = @($WinReResults | Where-Object { $_.Result -eq 'Skipped' }).Count
        $WinRe =
            if ($SkipWinRE) { @{ Status = 'NotServiced'; Reason = '-SkipWinRE was used' } }
            elseif ($SkipUpdates -or $SkipServicing) { @{ Status = 'NotServiced'; Reason = 'No updates were integrated' } }
            elseif ($UpdatePath) { @{ Status = 'NotServiced'; Reason = '-UpdatePath packages are applied to install.wim and boot.wim only' } }
            elseif ($script:LcuUpToDate) { @{ Status = 'NotServiced'; Reason = 'The media already carries the latest cumulative update' } }
            elseif (-not $SafeOsGroup) { @{ Status = 'NotServiced'; Reason = 'No Safe OS Dynamic Update was available' } }
            elseif ($WinReApplied -gt 0 -and $WinReFailed -gt 0) { @{ Status = 'PartiallyServiced'; Reason = "Failed for $WinReFailed edition(s), which keep the recovery image they shipped with" } }
            elseif ($WinReApplied -gt 0) { @{ Status = 'Serviced'; Reason = $null } }
            elseif ($WinReSkipped -gt 0 -and $WinReFailed -eq 0) { @{ Status = 'AlreadyCurrent'; Reason = 'Already at the build the Safe OS Dynamic Update delivers' } }
            elseif ($WinReFailed -gt 0) { @{ Status = 'Failed'; Reason = 'The Safe OS Dynamic Update failed to apply' } }
            else { @{ Status = 'NotServiced'; Reason = $null } }

        $Invariant  = [System.Globalization.CultureInfo]::InvariantCulture
        $TimeFormat = "yyyy-MM-dd'T'HH:mm:sszzz"

        # The stamp keeps these as Role=KB@date tokens for comparison, which nobody reading the media should have to parse.
        $CatalogSelection = @(foreach ($Token in @($script:ExpectedUpdateSet | Where-Object { "$_" -match '=' })) {
            $Role, $Value = "$Token" -split '=', 2
            if ($Value -match '^KB(\d+)@([\d-]*)$') {
                [ordered]@{
                    Role     = $Role
                    Kb       = "KB$($Matches[1])"
                    Released = if ($Matches[2]) { $Matches[2] } else { $null }
                    Title    = $script:CatalogTitles[$Role]
                }
            }
            else {
                [ordered]@{ Role = $Role; Kb = $null; Released = $null; Title = $null; Note = $(if ($Value -eq 'none') { 'Not found in the catalog' } else { $Value }) }
            }
        })

        # Anything not claimed by one of the catalog roles came from -UpdatePath.
        $PackageRoles = @{}
        $LcuFiles = @($script:Lcu | Where-Object { $_ })
        for ($n = 0; $n -lt $LcuFiles.Count; $n++) {
            $PackageRoles[(Split-Path -Leaf "$($LcuFiles[$n])")] = if ($n -eq $LcuFiles.Count - 1) { 'LCU' } else { 'Checkpoint' }
        }
        $OtherRoles = [ordered]@{ DotNet = $script:DotNet; SetupDU = $script:SetupDu; SafeOS = $script:SafeOs }
        foreach ($Role in @($OtherRoles.Keys)) {
            foreach ($File in @($OtherRoles[$Role] | Where-Object { $_ })) { $PackageRoles[(Split-Path -Leaf "$File")] = $Role }
        }
        # FromDownloadFolder is left behind on purpose. Only -AutoClean reads it, and only from the stamp.
        $Packages = @(foreach ($Record in @($script:UpdateFileRecords)) {
            $FileName = "$($Record.FileName)"
            [ordered]@{
                Kb       = if ($Record.Kb) { $Record.Kb } else { $null }
                Role     = if ($PackageRoles.ContainsKey($FileName)) { $PackageRoles[$FileName] } else { 'Supplied' }
                FileName = $FileName
                SizeMB   = $Record.SizeMB
                Sha256   = $Record.Sha256
            }
        })

        # Typed, unlike the strings the stamp hashes, so a script reading this gets real booleans and nulls.
        $BuildParameters = [ordered]@{}
        foreach ($ParamName in $script:BuildAffectingParameters) {
            $ParamValue = Get-Variable -Name $ParamName -ValueOnly -ErrorAction SilentlyContinue
            $BuildParameters[$ParamName] =
                if ($ParamValue -is [switch]) { $ParamValue.IsPresent }
                elseif ($null -eq $ParamValue -or "$ParamValue" -eq '') { $null }
                elseif ($AnonymousTattoo -and $ParamName -like '*Path') { Split-Path -Leaf "$ParamValue" }
                elseif ($ParamValue -is [array]) { , @($ParamValue | ForEach-Object { "$_" }) }
                else { $ParamValue }
        }

        $TattooInfo = [ordered]@{
            # Bumped whenever a field changes shape. Records written before this field existed are version 1.
            SchemaVersion = 2
            Build       = [ordered]@{
                # The tattoo goes on before oscdimg runs, so this is when the record was written, not when the ISO was.
                Started       = $script:ScriptStartTime.ToString($TimeFormat, $Invariant)
                Recorded      = (Get-Date).ToString($TimeFormat, $Invariant)
                Outcome       = if ($Failed.Count -gt 0 -or [int]$script:ServicingFailures -gt 0) { 'Completed with servicing warnings' } else { 'Completed' }
                ScriptVersion = $ScriptVersion
                IsoFileName   = Split-Path -Leaf $OutputIsoPath
                VolumeLabel   = $IsoVolumeLabel
                LogFile       = $LogFile
            }
            BuiltBy     = [ordered]@{
                Computer        = $env:COMPUTERNAME
                User            = "$env:USERDOMAIN\$env:USERNAME"
                OperatingSystem = "$($OsInfo.Caption) ($($OsInfo.Version))"
                PowerShell      = "$($PSVersionTable.PSVersion)"
                # Reuses the run header's read rather than asking Get-WinSystemLocale a second time.
                Locale          = [ordered]@{
                    ThreadCulture = "$($script:CurrentCulture.Name)"
                    UICulture     = "$($script:CurrentUICulture.Name)"
                    SystemLocale  = "$($script:SystemLocale)"
                }
                ScriptPath      = $script:ScriptPath
                CommandLine     = Get-ScriptCommandLine
            }
            SourceMedia = [ordered]@{
                FileName      = if ($SourceItem) { $SourceItem.Name } else { Split-Path -Leaf $ResolvedIso }
                SizeGB        = if ($SourceItem) { [math]::Round($SourceItem.Length / 1GB, 2) } else { 0 }
                Sha256        = $script:StampSourceHash
                Version       = $ImageVersionText
                FeatureUpdate = $FeatureName
                Architecture  = $ImageArch
                Language      = if ($script:MediaLanguage) { "$script:MediaLanguage" } else { $null }
                ImageCreated  = if ($ImageInfo.CreatedTime) { ([datetime]$ImageInfo.CreatedTime).ToString('yyyy-MM-dd', $Invariant) } else { $null }
                Editions      = $SourceEditions
            }
            Contents    = [ordered]@{
                FinalBuild         = if ($script:FinalBuildString) { $script:FinalBuildString } else { $ImageVersionText }
                EditionBuilds      = $script:EditionBuilds.ToArray()
                # Read from the offline hive while an edition was mounted to service it, since the media's
                # own language (SourceMedia.Language, above) is only what Setup offers, not what was captured.
                ImageLocale        = if ($script:FinalImageLocale) { "$script:FinalImageLocale" } else { $null }
                InstallImage       = Split-Path -Leaf $FinalInstallImage
                EditionsKept       = $KeptNames
                EditionsRemoved    = $RemovedNames
                EditionsNotUpdated = $UnpatchedNames
                AnswerFile         = if ($ResolvedUnattend) { [ordered]@{ FileName = 'autounattend.xml'; Source = Split-Path -Leaf $ResolvedUnattend; Sha256 = $script:UnattendHash } } else { $null }
                RecoveryImage      = [ordered]@{
                    Status   = $WinRe.Status
                    Reason   = $WinRe.Reason
                    SafeOsKb = if ($script:SafeOsKb) { "KB$($script:SafeOsKb)" } else { $null }
                    # Read from each edition's winre.wim header while it was mounted. Nothing else on the
                    # media says which recovery environment it will actually install.
                    Editions = @($script:WinReVersions | ForEach-Object {
                        $EntryIndex = if ($_.Label -match '^\[(\d+)\]') { [int]$Matches[1] } else { $null }
                        [ordered]@{ Index = $EntryIndex; Edition = ($_.Label -replace '^\[\d+\]\s*', ''); Before = $_.Before; After = $_.After }
                    })
                }
                ImageSizes         = @($script:WimSizes | ForEach-Object {
                    [ordered]@{ Image = $_.Label; StartedAs = $_.BeforeName; ShippedAs = $_.AfterName; BeforeMB = [math]::Round($_.Before / 1MB); AfterMB = [math]::Round($_.After / 1MB) }
                })
            }
            Drivers     = if ($ResolvedDriverPath) {
                [ordered]@{
                    Source        = if ($AnonymousTattoo) { Split-Path -Leaf $ResolvedDriverPath } else { $ResolvedDriverPath }
                    Sha256        = $script:DriverHash
                    AllowUnsigned = [bool]$AllowUnsignedDrivers
                    Targets       = @('install.wim, every serviced edition', 'boot.wim index 2 (Windows Setup)')
                    Packages      = @($script:DriverInfFiles | ForEach-Object { $_.Name })
                }
            }
            else { $null }
            ExtraFiles  = if ($ResolvedExtraFiles) {
                [ordered]@{
                    Source        = if ($AnonymousTattoo) { Split-Path -Leaf $ResolvedExtraFiles } else { $ResolvedExtraFiles }
                    Sha256        = $script:ExtraFilesHash
                    FileCount     = $script:ExtraFilesCopied
                    ReplacedCount = $script:ExtraFileOverwrites.Count
                    # Paths are relative to the root of the ISO, so this is exactly what a stock Microsoft
                    # ISO would have had instead.
                    Replaced      = $script:ExtraFileOverwrites.ToArray()
                    # Every file that went on, hashed, so what is on the media can be told apart from what
                    # the folder holds today.
                    Files         = $script:ExtraFileRecords
                }
            }
            else { $null }
            Stripped    = [ordered]@{
                # /StartComponentCleanup /ResetBase, after which the images cannot be rolled back to their original patch level.
                ResetBase        = ($UpdateGroups.Count -gt 0)
                ResidueStripped  = [bool]$StripImageResidue
                ResidueMB        = [math]::Round($script:TattooResidueMB, 0)
                # Only ever populated when the source ISO was captured from an installed machine rather
                # than downloaded from Microsoft, which is worth knowing about the media you are holding.
                # .ToArray() rather than @(), which throws "Argument types do not match" on 5.1.
                CaptureLeftovers = $script:TattooResidueFound.ToArray()
            }
            Updates     = [ordered]@{
                CatalogSelection = $CatalogSelection
                # Why the cumulative update is older than the catalog's newest, when an offline cap chose it.
                OfflineCap       = $script:OfflineLcuCapRecord
                Packages         = $Packages
                Servicing        = $script:TattooServicing.ToArray()
                FailedCount      = $Failed.Count
            }
            BuildParameters = $BuildParameters
        }
        if ($AnonymousTattoo) {
            foreach ($Key in 'Computer', 'User', 'ScriptPath', 'CommandLine') { $TattooInfo.BuiltBy.Remove($Key) }
            $TattooInfo.Build.Remove('LogFile')
            # Says the gap is deliberate, so nobody reads it as a record that failed to write.
            $TattooInfo.BuiltBy['IdentityOmitted'] = $true
        }

        Write-BuildTattoo -MediaRoot $ExtractDir -Info $TattooInfo -ScriptSource $script:ScriptPath | Out-Null
    }
}

#endregion

#region Recompile the ISO with oscdimg
Invoke-Task -Description 'Recompiling the bootable ISO...' -ScriptBlock {
    Write-HostTimestamp "  Writing to: $BuildIsoPath"
    # Remove any leftover ISO at the target path from a previous run so oscdimg starts clean.
    if (Test-Path -LiteralPath $BuildIsoPath) { Remove-Item -LiteralPath $BuildIsoPath -Force -ErrorAction SilentlyContinue }

    $BootArg = Get-OscdimgBootData -MediaRoot $ExtractDir
    if (-not $BootArg) {
        # Neither boot sector was found, so oscdimg will still build the ISO, but it may not be bootable.
        Write-HostTimestamp '  No boot sectors were found in the extracted media, so the resulting ISO may not be bootable.' -ForegroundColor Yellow
    }

    # oscdimg switches: -m (ignore the 4 GB image size limit), -o (de-duplicate identical files to save
    # space), -u2 (write a pure UDF file system, required for the large install.wim), -udfver102 (UDF
    # revision 1.02 for broad compatibility), -l (volume label). -bootdata makes the ISO bootable, and the
    # last two arguments are the source folder to package and the output ISO path.
    $OscdimgArgs = @('-m', '-o', '-u2', '-udfver102', "-l$IsoVolumeLabel")
    if ($BootArg) { $OscdimgArgs += "-bootdata:$BootArg" }
    $OscdimgArgs += @($ExtractDir, $BuildIsoPath)
    Write-HostTimestamp "  Volume label: $IsoVolumeLabel"

    # Throws if oscdimg fails or writes nothing. The full command and oscdimg's own output go to the .log.
    $OscdimgSummary = Invoke-Oscdimg -FilePath $Oscdimg -ArgumentList $OscdimgArgs -Destination $BuildIsoPath
    $SizeGB = [math]::Round((Get-Item -LiteralPath $BuildIsoPath).Length / 1GB, 2)
    $Written = Format-OscdimgSummary -Summary $OscdimgSummary
    Write-HostTimestamp "  New ISO created ($SizeGB GB)$(if ($Written) { ": $Written" })." -ForegroundColor Green
}

# One sequential copy at the end, rather than oscdimg writing across the wire for the length of the build.
if ($BuildIsoPath -ne $OutputIsoPath) {
    Invoke-Task -Description "Copying the finished ISO to $OutputIsoPath ..." -ScriptBlock {
        # Hashed while the file is still local, because the stamp wants this hash and reading 8 GB back off
        # a share to get it would cost about as much as the copy itself.
        if (-not $NoStamp) {
            Write-HostTimestamp '  Hashing the finished ISO before it leaves the local disk...'
            $script:OutputIsoSha256 = Get-Sha256 -Path $BuildIsoPath -ShowProgress
        }
        try {
            if (Test-Path -LiteralPath $OutputIsoPath) { Remove-Item -LiteralPath $OutputIsoPath -Force -ErrorAction SilentlyContinue }
            Copy-LargeFile -Path $BuildIsoPath -Destination $OutputIsoPath
        }
        catch {
            # The staged ISO is deliberately left behind, it is a finished build and only the copy failed.
            throw "The ISO was built but could not be copied to '$OutputIsoPath': $($_.Exception.Message). It is still at $BuildIsoPath, so you can move it there by hand."
        }
        Write-HostTimestamp "  The finished ISO is at $OutputIsoPath." -ForegroundColor Green
        Remove-Item -LiteralPath $BuildIsoPath -Force -ErrorAction SilentlyContinue
    }
}

#endregion

#region Build the recovery ISO (-RecoveryIsoPath)
$script:RecoveryIsoOutput = $null
if ($RecoveryIsoPath) {
    Invoke-Task -Description 'Building the recovery ISO...' -ScriptBlock {
        try {
            if (-not $script:RecoveryWinRe) {
                Write-HostTimestamp '  No recovery image was copied out of install.wim, so there is no recovery ISO to build.' -ForegroundColor Yellow
                return
            }
            # The boot managers in $ExtractDir were already matched to the serviced boot.wim.
            $script:RecoveryIsoOutput = New-RecoveryIso -WinReWim $script:RecoveryWinRe -BootSource $ExtractDir -Build $ImageBuild -Architecture $ImageArch
        }
        catch {
            # The installation ISO is already finished, so a recovery ISO that fails must not cost the run.
            Write-HostTimestamp "  The recovery ISO could not be built: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        finally {
            Remove-Item -LiteralPath $RecoveryMediaDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

#endregion

#region Report the final image contents (editions + build) before the working files are removed
Invoke-Task -Description 'Reading the final image details...' -ScriptBlock {
    $FallbackBuild = if ($FeatureName) { "$ImageVersionText ($FeatureName)" } else { $ImageVersionText }
    Show-FinalImageInfo -WimPath $FinalInstallImage -FallbackBuildString $FallbackBuild
}
Show-WinReVersions
Show-WimSizeComparison

#endregion

#region Cleanup the working extraction folder
Invoke-Task -Description 'Cleaning up the working extraction folder...' -ScriptBlock {
    try {
        Remove-Item -LiteralPath $ExtractDir -Recurse -Force -ErrorAction Stop
        Remove-Item -LiteralPath (Join-Path -Path $WorkRoot -ChildPath 'ServicingStack') -Recurse -Force -ErrorAction SilentlyContinue
        Write-HostTimestamp '  Removed the extracted media.' -ForegroundColor Green
    }
    catch {
        Write-HostTimestamp "  Could not fully remove $ExtractDir : $($_.Exception.Message). You can delete it manually." -ForegroundColor Yellow
    }
}

#endregion

#region Write the build stamp
# The record the next run compares itself against: what went in, what came out, and under which settings.
if (-not $NoStamp) {
    Invoke-Task -Description 'Writing the build stamp...' -ScriptBlock {
        $SourceItem = Get-Item -LiteralPath $ResolvedIso -ErrorAction SilentlyContinue
        $OutputItem = Get-Item -LiteralPath $OutputIsoPath -ErrorAction SilentlyContinue

        $UpdateRecords = @($script:UpdateFileRecords)

        $ParameterSet = Get-BuildParameterSet
        $OutputHash = $null
        if ($script:OutputIsoSha256) {
            $OutputHash = $script:OutputIsoSha256
        }
        elseif ($OutputItem) {
            Write-HostTimestamp "  Hashing the finished ISO ($([math]::Round($OutputItem.Length / 1GB, 2)) GB)..."
            $OutputHash = Get-Sha256 -Path $OutputItem.FullName -ShowProgress
        }
        # Taken from the image list read before the working folder was removed.
        $KeptEditionNames = @($InstallImages | Where-Object { $KeepIndexes -contains [int]$_.ImageIndex } | ForEach-Object { "$($_.ImageName)" })
        $Stamp = [ordered]@{
            SchemaVersion   = 1
            ScriptVersion   = $ScriptVersion
            CreatedUtc      = (Get-Date).ToUniversalTime().ToString('o')
            Computer        = $env:COMPUTERNAME
            Result          = if ($script:ServicingFailures -gt 0) { 'SuccessWithWarnings' } else { 'Success' }
            DurationMinutes = [math]::Round(((Get-Date) - $script:ScriptStartTime).TotalMinutes, 1)
            Source          = [ordered]@{
                Path             = if ($SourceItem) { $SourceItem.FullName } else { $ResolvedIso }
                FileName         = if ($SourceItem) { $SourceItem.Name } else { Split-Path -Leaf $ResolvedIso }
                Length           = if ($SourceItem) { $SourceItem.Length } else { 0 }
                LastWriteTimeUtc = if ($SourceItem) { $SourceItem.LastWriteTimeUtc.ToString('o') } else { '' }
                Sha256           = $script:StampSourceHash
                # Non-empty only when this run copied -IsoPath into $DlDir from a remote/cloud path, so
                # -AutoClean can tell a script-managed cached copy apart from the user's own ISO.
                RemoteOrigin     = if ($script:SourceLocalCopy) { "$script:SourceLocalCopy" } else { '' }
            }
            Image           = [ordered]@{
                Version       = $ImageVersionText
                Build         = $ImageBuild
                Ubr           = $ImageUbr
                FeatureUpdate = $FeatureName
                Architecture  = $ImageArch
                CatalogArch   = $CatalogArch
                # The next run reads this back before extracting anything, since the catalog product name
                # differs between Server and client and there is no image to ask yet at that point.
                Server        = [bool]$script:EffectiveServer
                FinalBuild    = $script:FinalBuildString
            }
            Updates         = [ordered]@{
                # What the catalog was offering at build time - this is what a later run compares against.
                Catalog    = @($script:ExpectedUpdateSet | Where-Object { $_ })
                # Set when an offline cap chose the cumulative update. Informational, not compared.
                OfflineCap = $script:OfflineLcuCapRecord
                Files      = $UpdateRecords
            }
            Output          = [ordered]@{
                Path     = $OutputIsoPath
                FileName = if ($OutputItem) { $OutputItem.Name } else { Split-Path -Leaf $OutputIsoPath }
                SizeGB   = if ($OutputItem) { [math]::Round($OutputItem.Length / 1GB, 2) } else { 0 }
                Sha256   = $OutputHash
                Editions = $KeptEditionNames
            }
            Parameters      = $ParameterSet
            ParametersHash  = Get-BuildParameterHash -Set $ParameterSet
        }
        Write-BuildStamp -Stamp $Stamp
    }
}

#endregion

#region Housekeeping (-AutoClean)
if ($AutoClean) {
    Invoke-Task -Description 'Cleaning up old downloads and ISOs (-AutoClean)...' -ScriptBlock {
        Invoke-AutoClean -CurrentStamp (Read-BuildStamp) -History (Get-BuildStampHistory) -KeepIsoCount $KeepIsoCount -Protected @($ResolvedIso, $OutputIsoPath, $script:RecoveryIsoOutput)
    }
}

#endregion

#region Timing summary
$TotalElapsed = (Get-Date) - $script:ScriptStartTime
if ($script:StepTimings.Count -gt 0) {
    Write-HostTimestamp 'Time spent on each step:' -ForegroundColor Cyan
    $NameWidth = ($script:StepTimings | ForEach-Object { $_.Description.Length } | Measure-Object -Maximum).Maximum
    if ($NameWidth -gt 70) { $NameWidth = 70 }
    foreach ($Step in $script:StepTimings) {
        $Label = if ($Step.Description.Length -gt $NameWidth) { $Step.Description.Substring(0, $NameWidth - 3) + '...' } else { $Step.Description }
        Write-HostLog ("  {0,-$NameWidth}  {1,10}" -f $Label, (Format-Duration $Step.Duration))
    }
    $Slowest = $script:StepTimings | Sort-Object -Property Duration -Descending | Select-Object -First 1
    Write-Host ''
    Write-HostTimestamp "Longest step: $($Slowest.Description) ($(Format-Duration $Slowest.Duration))"
}
Write-HostTimestamp "Total run time: $(Format-Duration $TotalElapsed) (started $($script:ScriptStartTime.ToString('HH:mm:ss')), finished $((Get-Date).ToString('HH:mm:ss')))" -ForegroundColor Cyan
Write-Host $LineBreak

# What people copy out of a finished run, in one place.
$Summary = [ordered]@{ 'ISO' = $OutputIsoPath }
$FinishedIso = Get-Item -LiteralPath $OutputIsoPath -ErrorAction SilentlyContinue
if ($FinishedIso) { $Summary['Size'] = '{0:N2} GB' -f ($FinishedIso.Length / 1GB) }
if ($script:FinalBuildString) { $Summary['Build'] = "$script:FinalBuildString" }
$SummaryEditions = @($InstallImages | Where-Object { $_ -and $KeepIndexes -contains [int]$_.ImageIndex } | ForEach-Object { "$($_.ImageName)" })
if ($SummaryEditions.Count -gt 0) { $Summary['Editions'] = $SummaryEditions -join ', ' }
if ($script:RecoveryIsoOutput) { $Summary['Recovery ISO'] = $script:RecoveryIsoOutput }
$Summary['Run time'] = Format-Duration $TotalElapsed
if (-not $SkipTattoo) { $Summary['Build record'] = '\WISO-Build on the ISO' }
Write-SummaryBox -Title 'Done. Your updated Windows installation ISO is ready' -Rows $Summary
Write-Host ''
# Every package that failed on any image, boot.wim and the recovery image included, so the warnings that scrolled
# past during servicing are not the only place a failure shows.
$FailedServicing = @($script:TattooServicing | Where-Object { $_.Result -eq 'Failed' })
if ($FailedServicing.Count -gt 0 -or $script:ServicingFailures -gt 0) {
    Write-HostTimestamp "Some updates didn't apply. The ISO is still valid and bootable, but these images are missing them:" -ForegroundColor Yellow
    foreach ($Failure in $FailedServicing) {
        Write-HostLog "  - $($Failure.Package) on $($Failure.Image)$(if ($Failure.Detail) { ": $($Failure.Detail)" })" -ForegroundColor Yellow
    }
    $DismLogFolder = Join-Path -Path $LogDir -ChildPath "Windows-ISO-Updater_${LogStamp}_DISM"
    if (Test-Path -LiteralPath $DismLogFolder) { Write-HostTimestamp "  DISM's log for each one is in $DismLogFolder" -ForegroundColor DarkYellow }
    else { Write-HostTimestamp '  Details are in C:\Windows\Logs\DISM\dism.log.' -ForegroundColor DarkYellow }
    Write-Host ''
}
Write-HostLog 'You can write it to a USB drive (e.g. with Rufus) or use it for a clean install or in-place upgrade.'
Write-Host $LineBreak

Remove-WorkPathDefenderExclusion
Write-HostTimestamp 'Windows ISO Updater script finished.' -ForegroundColor Green
Complete-ConsoleRun
if (-not $Unattended -and -not $SkipInteractive) {
    Read-Host -Prompt 'Press enter to exit'
}

#endregion

#region End Logging
# Stop logging
Stop-RunLogging
#endregion
