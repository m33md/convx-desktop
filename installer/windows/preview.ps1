# Runs Convx's setup .exe the way a person would and takes a screenshot of each page, so the setup
# window can be checked without a Windows PC. It also checks that installing, updating and
# uninstalling really put Convx in place and take it away. For CI runners: it installs Convx.
# Runs in Windows PowerShell 5.1 (System.Drawing). Kept ASCII-only for that reason.
param(
    [Parameter(Mandatory)] [string] $Setup,
    [Parameter(Mandatory)] [string] $Msi,
    [Parameter(Mandatory)] [string] $OutDir,
    # The setup on the download page now, if there is one from another commit: this one has to update
    # a Convx it installed.
    [string] $Previous = ''
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force $OutDir | Out-Null
$Setup = (Resolve-Path $Setup).Path
$Msi = (Resolve-Path $Msi).Path
$OutDir = (Resolve-Path $OutDir).Path

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public static class SetupUi {
    delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32")] static extern bool EnumWindows(EnumProc proc, IntPtr p);
    [DllImport("user32")] static extern bool EnumChildWindows(IntPtr parent, EnumProc proc, IntPtr p);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int n);
    [DllImport("user32")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32")] static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32")] static extern int GetDlgCtrlID(IntPtr h);
    [DllImport("user32")] static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [DllImport("user32")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32")] static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder sb, int n);

    static string Text(IntPtr h) {
        var sb = new StringBuilder(1024);
        GetWindowTextW(h, sb, sb.Capacity);
        return sb.ToString();
    }

    public static IntPtr Find(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, p) => {
            if (IsWindowVisible(h) && Text(h) == title) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static string[] Texts(IntPtr parent) {
        var all = new List<string>();
        EnumChildWindows(parent, (h, p) => {
            if (IsWindowVisible(h)) { var t = Text(h); if (t.Length > 0) all.Add(t); }
            return true;
        }, IntPtr.Zero);
        return all.ToArray();
    }

    // Clicks the visible, enabled button whose text is exactly this, as Windows would report it.
    public static bool Click(IntPtr parent, string text) {
        IntPtr button = IntPtr.Zero;
        EnumChildWindows(parent, (h, p) => {
            if (IsWindowVisible(h) && IsWindowEnabled(h) && Text(h) == text) { button = h; return false; }
            return true;
        }, IntPtr.Zero);
        if (button == IntPtr.Zero) return false;
        PostMessageW(parent, 0x0111 /* WM_COMMAND, BN_CLICKED */, (IntPtr)(GetDlgCtrlID(button) & 0xFFFF), button);
        return true;
    }

    // A message box with this title (Windows' dialog class), such as the error the setup shows
    // before its Failure page.
    public static IntPtr FindBox(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, p) => {
            if (!IsWindowVisible(h) || Text(h) != title) return true;
            var sb = new StringBuilder(64);
            GetClassNameW(h, sb, sb.Capacity);
            if (sb.ToString() == "#32770") { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // Presses a message box's button by its id (1 OK, 2 Cancel, 3 Abort).
    public static void Answer(IntPtr box, int id) { PostMessageW(box, 0x0111, (IntPtr)id, IntPtr.Zero); }

    public static void Close(IntPtr h) { PostMessageW(h, 0x0010 /* WM_CLOSE */, IntPtr.Zero, IntPtr.Zero); }

    public static void Shot(IntPtr h, string path) {
        RECT r;
        GetWindowRect(h, out r);
        using (var bmp = new Bitmap(r.R - r.L, r.B - r.T, PixelFormat.Format32bppArgb)) {
            using (var g = Graphics.FromImage(bmp)) {
                IntPtr hdc = g.GetHdc();
                PrintWindow(h, hdc, 2 /* PW_RENDERFULLCONTENT */);
                g.ReleaseHdc(hdc);
            }
            bmp.Save(path, ImageFormat.Png);
        }
    }
}
'@

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

// Notes every file change under some folders while an update runs.
public class ShortcutWatch : IDisposable {
    readonly List<FileSystemWatcher> watchers = new List<FileSystemWatcher>();
    readonly List<string> seen = new List<string>();

    public ShortcutWatch(string[] folders) {
        foreach (var folder in folders) {
            if (!Directory.Exists(folder)) continue;
            var w = new FileSystemWatcher(folder);
            w.IncludeSubdirectories = true;
            w.InternalBufferSize = 65536;
            w.NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size;
            FileSystemEventHandler note = (s, e) => Add(e.ChangeType + " " + e.FullPath);
            w.Created += note;
            w.Deleted += note;
            w.Changed += note;
            w.Renamed += (s, e) => Add("Renamed " + e.OldFullPath + " -> " + e.FullPath);
            w.Error += (s, e) => Add("Error " + e.GetException().Message);
            w.EnableRaisingEvents = true;
            watchers.Add(w);
        }
    }

    void Add(string what) { lock (seen) seen.Add(what); }

    public string[] Events { get { lock (seen) return seen.ToArray(); } }

    public void Dispose() { foreach (var w in watchers) w.Dispose(); }

    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32", SetLastError = true)] static extern bool GetFileInformationByHandle(SafeFileHandle h, out Info info);

    // The file's id on its volume: a file deleted and made again under the same name gets a new one.
    public static string Id(string path) {
        if (!File.Exists(path)) return "none";
        using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
            Info info;
            if (!GetFileInformationByHandle(f.SafeFileHandle, out info)) return "unknown";
            return (((ulong)info.IndexHigh << 32) | info.IndexLow).ToString("x");
        }
    }
}
'@
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

$exe = Join-Path $env:LOCALAPPDATA 'Convx\Convx.exe'
$desktopDir = [Environment]::GetFolderPath('Desktop')
$programsDir = [Environment]::GetFolderPath('Programs')
$desktopLink = Join-Path $desktopDir 'Convx.lnk'
$menuLink = Join-Path $programsDir 'Convx\Convx.lnk'
$script:failures = @()

function Start-Setup([string] $log, [string[]] $more = @()) {
    $arguments = @('-log', (Join-Path $OutDir $log)) + $more
    $process = Start-Process -FilePath $Setup -ArgumentList $arguments -PassThru
    for ($i = 0; $i -lt 120; $i++) {
        $window = [SetupUi]::Find('Convx Setup')
        if ($window -ne [IntPtr]::Zero) { return @{ Process = $process; Window = $window } }
        Start-Sleep -Milliseconds 250
    }
    throw 'The setup window never opened'
}

function Wait-For($setup, [string] $pattern, [int] $seconds = 60) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        $texts = [SetupUi]::Texts($setup.Window)
        if ($texts | Where-Object { $_ -like $pattern }) { return }
        Start-Sleep -Milliseconds 300
    }
    throw "The setup never showed '$pattern'. It shows: $(([SetupUi]::Texts($setup.Window)) -join ' | ')"
}

function Shot($setup, [string] $name) {
    Start-Sleep -Milliseconds 800
    [SetupUi]::Shot($setup.Window, (Join-Path $OutDir "$name.png"))
    Write-Host "Screenshot $name shows: $(([SetupUi]::Texts($setup.Window)) -join ' | ')"
}

function Click($setup, [string] $text) {
    if (-not [SetupUi]::Click($setup.Window, $text)) {
        throw "No '$text' button. It shows: $(([SetupUi]::Texts($setup.Window)) -join ' | ')"
    }
}

function Finish($setup) {
    if (-not $setup.Process.HasExited) {
        [SetupUi]::Close($setup.Window)
        if (-not $setup.Process.WaitForExit(30000)) { $setup.Process.Kill() }
    }
    Write-Host "Setup exited with $($setup.Process.ExitCode)"
}

function Step([string] $name, [scriptblock] $body) {
    Write-Host "== $name"
    try { & $body } catch {
        Write-Host "::warning::$name failed: $($_.Exception.Message)"
        $script:failures += $name
    }
    Get-Process | Where-Object { $_.Path -eq $Setup } | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Entries {
    Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' |
        ForEach-Object { Get-ItemProperty $_.PSPath } |
        Where-Object { $_.DisplayName -like 'Convx*' } |
        ForEach-Object { "$($_.DisplayName) $($_.DisplayVersion) (hidden: $([bool] $_.SystemComponent))" }
}

# Where Explorer shows a desktop icon, as "x,y" on the screen, or '' when there's no desktop to ask.
function Desktop-Spot([string] $name) {
    $ae = [System.Windows.Automation.AutomationElement]
    $both = [System.Windows.Automation.Condition[]] @(
        (New-Object System.Windows.Automation.PropertyCondition($ae::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)),
        (New-Object System.Windows.Automation.PropertyCondition($ae::NameProperty, $name)))
    $item = New-Object System.Windows.Automation.AndCondition -ArgumentList (, $both)
    try {
        foreach ($class in 'Progman', 'WorkerW') {
            $windows = $ae::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children,
                (New-Object System.Windows.Automation.PropertyCondition($ae::ClassNameProperty, $class)))
            foreach ($window in $windows) {
                $found = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $item)
                if ($found) {
                    $r = $found.Current.BoundingRectangle
                    if (-not $r.IsEmpty -and -not [double]::IsInfinity($r.X)) { return "$([int] $r.X),$([int] $r.Y)" }
                }
            }
        }
    } catch { Write-Host "Couldn't ask Explorer about the desktop: $($_.Exception.Message)" }
    return ''
}

# A file on the desktop, so the shortcut a setup makes next lands in the spot after it. Once the file
# is gone that first spot is free, and a shortcut deleted and made again would move there.
function Hold-Spot {
    $file = Join-Path $desktopDir 'Convx spot.txt'
    Set-Content $file 'holds a spot'
    Start-Sleep -Seconds 3
    Write-Host "The placeholder sits at $(Desktop-Spot 'Convx spot.txt')$(Desktop-Spot 'Convx spot')"
    return $file
}

function Free-Spot([string] $file) {
    Remove-Item $file -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
}

function Shortcuts {
    @{ Desktop = [ShortcutWatch]::Id($desktopLink); Menu = [ShortcutWatch]::Id($menuLink); Spot = (Desktop-Spot 'Convx') }
}

# What an update did to the shortcuts that someone would notice: a shortcut deleted or made again,
# or the desktop icon in another spot.
function Shortcut-Changes($before, $after, [string[]] $events) {
    Write-Host "Desktop shortcut: id $($before.Desktop) -> $($after.Desktop), at '$($before.Spot)' -> '$($after.Spot)'; Start menu shortcut: id $($before.Menu) -> $($after.Menu)"
    Write-Host "File changes on the desktop and in the Start menu while it ran:"
    $events | ForEach-Object { Write-Host "  $_" }
    $changes = @()
    if ($before.Desktop -eq 'none') { $changes += 'there was no desktop shortcut before the update' }
    if ($after.Desktop -eq 'none') { $changes += 'the desktop shortcut is gone' }
    elseif ($after.Desktop -ne $before.Desktop) { $changes += 'the desktop shortcut is a new file' }
    if ($after.Menu -eq 'none') { $changes += 'the Start menu shortcut is gone' }
    elseif ($after.Menu -ne $before.Menu) { $changes += 'the Start menu shortcut is a new file' }
    $gone = @($events | Where-Object { $_ -match '^(Deleted|Renamed) ' -and $_ -match '\\Convx(\.lnk)?( ->|$)' })
    if ($gone.Count) { $changes += "a shortcut was deleted or replaced ($($gone -join '; '))" }
    if ($before.Spot -and $after.Spot -and $after.Spot -ne $before.Spot) { $changes += "the desktop icon moved from $($before.Spot) to $($after.Spot)" }
    if (-not $before.Spot -or -not $after.Spot) { Write-Host "Explorer showed no desktop icons to compare, so only the files were checked" }
    return , $changes
}

Step 'An older install from the .msi, then the setup updates it' {
    $msiLog = Join-Path $OutDir 'msi-only.log'
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$Msi`"", '/qn', '/l*v', "`"$msiLog`"") -PassThru -Wait
    Write-Host "msiexec exited with $($p.ExitCode); Convx.exe there: $(Test-Path $exe)"
    $s = Start-Setup 'update.log'
    Wait-For $s 'Update Convx'
    Shot $s '1-update'
    Click $s 'Update'
    Wait-For $s 'Updating Convx*' 30
    Shot $s '2-updating'
    Wait-For $s 'Convx is ready' 300
    Shot $s '3-ready'
    Write-Host "Convx.exe there: $(Test-Path $exe)"
    Write-Host "Installed apps: $((Entries) -join '; ')"
    Click $s 'Close'
    $s.Process.WaitForExit(30000) | Out-Null
    Finish $s
    foreach ($link in $desktopLink, $menuLink) { if (-not (Test-Path $link)) { throw "No $link after the update" } }
    $target = (New-Object -ComObject WScript.Shell).CreateShortcut($desktopLink).TargetPath
    Write-Host "The desktop shortcut opens $target"
    if ($target -ne $exe) { throw "The desktop shortcut opens $target, not $exe" }
}

Step 'Run again, then uninstall' {
    $s = Start-Setup 'uninstall.log'
    Wait-For $s 'Convx is installed'
    Shot $s '4-installed'
    Click $s 'Uninstall'
    Wait-For $s 'Removing Convx*' 30
    Shot $s '5-removing'
    Wait-For $s 'Convx was removed' 300
    Shot $s '6-removed'
    Write-Host "Convx.exe still there: $(Test-Path $exe)"
    Write-Host "Installed apps: $((Entries) -join '; ')"
    Finish $s
    # Uninstalling takes the shortcuts, the shortcuts package and jpackage's registry keys with it.
    foreach ($left in $desktopLink, (Split-Path -Parent $menuLink), 'HKCU:\Software\Convx\Convx') {
        if (Test-Path $left) { throw "$left is still there after uninstalling" }
    }
    if (Entries | Where-Object { $_ -like 'Convx shortcuts*' }) { throw 'The shortcuts package is still installed' }
}

Step 'On 32-bit Windows: a plain message, nothing installed' {
    $s = Start-Setup 'needs-64-bit.log' @('ConvxCheckAs32Bit=1')
    Wait-For $s 'Needs 64-bit Windows' 30
    Wait-For $s 'This PC runs 32-bit Windows*' 10
    Shot $s '11-needs-64-bit'
    Finish $s
    if (Test-Path $exe) { throw 'Convx was installed anyway' }
}

Step 'A fresh install that fails (a drive that does not exist)' {
    $s = Start-Setup 'failure.log' @('InstallFolder=Q:\Nowhere\Convx')
    Wait-For $s 'Install Convx'
    Shot $s '7-install'
    Click $s 'Install'
    # Windows Installer's own error comes first, in a message box; answer it as a person would.
    $deadline = (Get-Date).AddSeconds(180)
    $answered = $false
    while ((Get-Date) -lt $deadline -and -not ([SetupUi]::Texts($s.Window) | Where-Object { $_ -like 'Setup didn*' })) {
        $box = [SetupUi]::FindBox('Convx Setup')
        if ($box -ne [IntPtr]::Zero -and -not $answered) {
            Start-Sleep -Milliseconds 500
            [SetupUi]::Shot($box, (Join-Path $OutDir '8-error-box.png'))
            Write-Host "Error box says: $(([SetupUi]::Texts($box)) -join ' | ')"
            foreach ($id in 2, 3, 1) {
                [SetupUi]::Answer($box, $id)
                Start-Sleep -Milliseconds 800
                if ([SetupUi]::FindBox('Convx Setup') -eq [IntPtr]::Zero) { break }
            }
            $answered = $true
        }
        Start-Sleep -Milliseconds 300
    }
    Wait-For $s 'Setup didn*' 30
    Shot $s '9-failed'
    Finish $s
}

Step 'The updater way: /passive with the install folder' {
    $s = Start-Setup 'passive.log' @('/passive', '/norestart', "InstallFolder=$(Split-Path -Parent $exe)")
    Wait-For $s 'Installing Convx*' 60
    Shot $s '10-passive'
    if (-not $s.Process.WaitForExit(300000)) { throw 'The passive install never finished' }
    Write-Host "Passive setup exited with $($s.Process.ExitCode); Convx.exe there: $(Test-Path $exe)"
}

if ($Previous) {
    # The same update as below, made by Convx's MSI alone: the old Convx's shortcuts are deleted and
    # made again. Shows that the checks below would see an icon that moved.
    Step 'An update without the shortcuts package (for comparison)' {
        $p = Start-Process -FilePath $Setup -ArgumentList @('/uninstall', '/quiet', '-log', "`"$(Join-Path $OutDir 'clean-0.log')`"") -PassThru -Wait
        Write-Host "Uninstall before it exited with $($p.ExitCode)"
        $spot = Hold-Spot
        $p = Start-Process -FilePath $Previous -ArgumentList @('/quiet', '/norestart', '-log', "`"$(Join-Path $OutDir 'comparison-download-page.log')`"") -PassThru -Wait
        Write-Host "The download page's setup exited with $($p.ExitCode)"
        Free-Spot $spot
        $before = Shortcuts
        $watch = New-Object ShortcutWatch -ArgumentList (, [string[]] @($desktopDir, $programsDir))
        $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$Msi`"", '/qn', '/l*v', "`"$(Join-Path $OutDir 'comparison-msi.log')`"") -PassThru -Wait
        Start-Sleep -Seconds 3
        $events = $watch.Events
        $watch.Dispose()
        Write-Host "The MSI on its own exited with $($p.ExitCode)"
        $changes = Shortcut-Changes $before (Shortcuts) $events
        if ($changes.Count) { Write-Host "As expected, without the shortcuts package: $($changes -join '; ')" }
        else { Write-Host '::warning::Without the shortcuts package the shortcuts stayed too, so the checks below may not see a moved icon' }
        Start-Process msiexec.exe -ArgumentList @('/x', "`"$Msi`"", '/qn') -Wait
        Start-Process -FilePath $Previous -ArgumentList @('/uninstall', '/quiet') -Wait
        foreach ($left in $desktopLink, $menuLink) {
            if (Test-Path $left) { Write-Host "Removing a leftover $left"; Remove-Item $left -Force }
        }
    }

    # Someone with the setup from the download page runs this one: it updates Convx in place rather
    # than opening on the Uninstall page, Installed apps lists one Convx afterwards, and the desktop
    # icon stays in the spot it had.
    Step 'The setup on the download page, then this one updates it' {
        $p = Start-Process -FilePath $Setup -ArgumentList @('/uninstall', '/quiet', '-log', "`"$(Join-Path $OutDir 'clean.log')`"") -PassThru -Wait
        Write-Host "Uninstall before it exited with $($p.ExitCode); Convx.exe there: $(Test-Path $exe)"
        $spot = Hold-Spot
        $p = Start-Process -FilePath $Previous -ArgumentList @('/quiet', '/norestart', '-log', "`"$(Join-Path $OutDir 'download-page.log')`"") -PassThru -Wait
        Write-Host "The download page's setup exited with $($p.ExitCode); Installed apps: $((Entries) -join '; ')"
        if (-not (Test-Path $exe)) { throw "The download page's setup didn't install Convx" }
        Free-Spot $spot
        # Covers saved by a Convx that kept its cache in the install folder, and by one that keeps it
        # in Convx Cache beside it: an update empties the install folder, never Convx Cache.
        $inInstall = Join-Path (Split-Path -Parent $exe) 'local-covers'
        $inCache = Join-Path $env:LOCALAPPDATA 'Convx Cache\local-covers'
        New-Item -ItemType Directory -Force $inInstall, $inCache | Out-Null
        Set-Content (Join-Path $inInstall 'probe.img') 'install folder'
        Set-Content (Join-Path $inCache 'probe.img') 'cache'
        $before = Shortcuts
        $watch = New-Object ShortcutWatch -ArgumentList (, [string[]] @($desktopDir, $programsDir))
        $s = Start-Setup 'update-download-page.log'
        Wait-For $s 'Update Convx'
        Shot $s '12-update-download-page'
        Click $s 'Update'
        Wait-For $s 'Convx is ready' 300
        Shot $s '13-updated-download-page'
        Click $s 'Close'
        $s.Process.WaitForExit(30000) | Out-Null
        Finish $s
        Start-Sleep -Seconds 3
        $events = $watch.Events
        $watch.Dispose()
        $changes = Shortcut-Changes $before (Shortcuts) $events
        if ($changes.Count) { throw "The update moved the shortcuts: $($changes -join '; ')" }
        Write-Host 'The update kept both shortcuts, and the desktop icon in its spot'
        $listed = @(Entries | Where-Object { $_ -like '*(hidden: False)' })
        Write-Host "Installed apps: $((Entries) -join '; ')"
        if ($listed.Count -ne 1) { throw "Installed apps lists $($listed.Count) Convx" }
        if (-not (Test-Path $exe)) { throw 'Convx.exe is gone after the update' }
        Write-Host "After the update, the install folder's cover is there: $(Test-Path (Join-Path $inInstall 'probe.img')); Convx Cache's: $(Test-Path (Join-Path $inCache 'probe.img'))"
        if (-not (Test-Path (Join-Path $inCache 'probe.img'))) { throw 'The update emptied Convx Cache' }
        # The updated Convx itself writes its log in Convx Cache.
        $logs = Join-Path $env:LOCALAPPDATA 'Convx Cache\logs'
        $app = Start-Process -FilePath $exe -PassThru
        for ($i = 0; $i -lt 90 -and -not (Test-Path (Join-Path $logs 'convx.log')); $i++) { Start-Sleep -Seconds 1 }
        Start-Sleep -Seconds 20
        Stop-Process -Id $app.Id -Force -ErrorAction SilentlyContinue
        $log = Join-Path $logs 'convx.log'
        if (-not (Test-Path $log)) { throw 'The updated Convx wrote no log in Convx Cache' }
        Copy-Item $log (Join-Path $OutDir 'updated-convx.log')
        Write-Host "The updated Convx's log starts:"
        Get-Content $log -TotalCount 40 | ForEach-Object { Write-Host "  $_" }
    }
}

Get-ChildItem $env:TEMP -Filter '*.log' -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'Convx*' } | Copy-Item -Destination $OutDir -ErrorAction SilentlyContinue
if ($script:failures.Count) { throw "Failed: $($script:failures -join ', ')" }
Write-Host 'Every step worked'
