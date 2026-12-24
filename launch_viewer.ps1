param(
    [string]$GodotExe = $env:GODOT48_EXE,
    [string]$WsUrl = $env:SAIVERSE_WS_URL,
    [string]$OpenXrJson = $env:XR_RUNTIME_JSON,
    [string]$StopSignalFile = '',
    [switch]$DesktopPreview,
    [switch]$NoWatch
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$viewerDir = Join-Path $scriptDir 'srd-viewer'

if (-not $GodotExe) {
    $saiverseHome = if ($env:SAIVERSE_HOME) { $env:SAIVERSE_HOME } else { Join-Path $env:USERPROFILE '.saiverse' }
    $candidates = @(
        (Join-Path $saiverseHome 'user_data\addon_data\saiverse-srd-display-addon\godot\Godot_v4.8-stable_win64.exe'),
        (Join-Path $scriptDir 'godot\Godot_v4.8-stable_win64.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $GodotExe = $c; break }
    }
}
if (-not $GodotExe -or -not (Test-Path $GodotExe)) {
    Write-Error "Godot 4.8 executable not found. Run addon setup or pass -GodotExe / set GODOT48_EXE."
    exit 1
}

if (-not $WsUrl) {
    $WsUrl = 'ws://127.0.0.1:8000/api/room-view/live?role=viewer'
}
# Note: Do NOT set XR_RUNTIME_JSON by default for Sony SRD runtime — 実機検証で
# XR_RUNTIME_JSON を明示指定するとレンチキュラー色分離 (黄/紫) が発生する挙動を確認済み。
# 明示引数 -OpenXrJson が渡されたときのみ設定し、通常は OS のアクティブランタイムを使う。

# Refresh system PATH & Sentech/Sony env vars for SRD runtime DLL resolution
$machPath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($machPath) { $env:Path = "$machPath;$userPath" }
foreach ($k in @('GENICAM_GENTL64_PATH','STAPI_GENICAM_GENTL64_PATH_V1_5','STAPI_BIN_PATH_V1_1')) {
    $v = [Environment]::GetEnvironmentVariable($k, 'Machine')
    if ($v) { Set-Item "Env:$k" $v }
}

$env:SAIVERSE_WS_URL = $WsUrl
if ($OpenXrJson) {
    $env:XR_RUNTIME_JSON = $OpenXrJson
} else {
    Remove-Item Env:XR_RUNTIME_JSON -ErrorAction SilentlyContinue
}

if ($DesktopPreview -or $NoWatch) {
    Remove-Item Env:SRD_SUPERVISED -ErrorAction SilentlyContinue
    $xrMode = if ($DesktopPreview) { 'off' } else { 'on' }
    & $GodotExe --path $viewerDir --xr-mode $xrMode
    exit $LASTEXITCODE
}

# DPI-aware Win32 helper for ELF-MN1 monitor & Sony OpenXR overlay window inspection (<5ms/poll)
if (-not ('SrdSupervisorNative' -as [type])) {
    Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class SrdMonitorInfo {
    public string DeviceName;
    public string MonitorId;
    public bool IsPrimary;
    public int Left, Top, Right, Bottom;
    public int Width { get { return Right - Left; } }
    public int Height { get { return Bottom - Top; } }
    public string Key() {
        return string.Format("{0}:{1},{2},{3},{4}", DeviceName, Left, Top, Right, Bottom);
    }
}

public class SrdWindowInfo {
    public IntPtr Hwnd;
    public uint Pid;
    public string Title;
    public int Left, Top, Right, Bottom;
    public int Width { get { return Right - Left; } }
    public int Height { get { return Bottom - Top; } }
}

public static class SrdSupervisorNative {
    const uint WM_CLOSE = 0x0010;

    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr dwData);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX lpmi);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);
    delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct MONITORINFOEX {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szDevice;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public uint StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }

    public static void EnablePerMonitorDpi() {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch {}
    }

    public static SrdMonitorInfo FindElfMn1Monitor() {
        EnablePerMonitorDpi();
        SrdMonitorInfo exact = null;
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data) => {
            var mi = new MONITORINFOEX();
            mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
            if (GetMonitorInfo(hMon, ref mi)) {
                var dd = new DISPLAY_DEVICE();
                dd.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                uint mIdx = 0;
                while (EnumDisplayDevices(mi.szDevice, mIdx, ref dd, 1)) {
                    mIdx++;
                    string monId = dd.DeviceID ?? "";
                    bool active = (dd.StateFlags & 1) != 0;
                    if (active && monId.IndexOf("SNY0879", StringComparison.OrdinalIgnoreCase) >= 0) {
                        exact = new SrdMonitorInfo {
                            DeviceName = mi.szDevice,
                            MonitorId = monId,
                            IsPrimary = (mi.dwFlags & 1) != 0,
                            Left = mi.rcMonitor.Left,
                            Top = mi.rcMonitor.Top,
                            Right = mi.rcMonitor.Right,
                            Bottom = mi.rcMonitor.Bottom,
                        };
                        return false;
                    }
                    dd.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                }
            }
            return true;
        }, IntPtr.Zero);
        return exact;
    }

    public static SrdWindowInfo FindWindowByExactTitle(string exactTitle) {
        EnablePerMonitorDpi();
        SrdWindowInfo found = null;
        EnumWindows((IntPtr hWnd, IntPtr lParam) => {
            if (!IsWindowVisible(hWnd)) return true;
            var sb = new StringBuilder(256);
            GetWindowText(hWnd, sb, sb.Capacity);
            string title = sb.ToString();
            if (string.Equals(title, exactTitle, StringComparison.Ordinal)) {
                RECT rc;
                if (GetWindowRect(hWnd, out rc)) {
                    uint pid = 0;
                    GetWindowThreadProcessId(hWnd, out pid);
                    found = new SrdWindowInfo {
                        Hwnd = hWnd,
                        Pid = pid,
                        Title = title,
                        Left = rc.Left,
                        Top = rc.Top,
                        Right = rc.Right,
                        Bottom = rc.Bottom,
                    };
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static List<SrdWindowInfo> FindWindowsContainingTitle(string needle) {
        EnablePerMonitorDpi();
        var list = new List<SrdWindowInfo>();
        EnumWindows((IntPtr hWnd, IntPtr lParam) => {
            var sb = new StringBuilder(256);
            GetWindowText(hWnd, sb, sb.Capacity);
            string title = sb.ToString();
            if (!string.IsNullOrEmpty(title) && title.IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) {
                RECT rc;
                GetWindowRect(hWnd, out rc);
                uint pid = 0;
                GetWindowThreadProcessId(hWnd, out pid);
                list.Add(new SrdWindowInfo {
                    Hwnd = hWnd,
                    Pid = pid,
                    Title = title,
                    Left = rc.Left,
                    Top = rc.Top,
                    Right = rc.Right,
                    Bottom = rc.Bottom,
                });
            }
            return true;
        }, IntPtr.Zero);
        return list;
    }

    public static void SendClose(IntPtr hWnd) {
        if (hWnd != IntPtr.Zero) {
            PostMessage(hWnd, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
        }
    }
}
"@
}

[SrdSupervisorNative]::EnablePerMonitorDpi()

function Write-SupervisorLog([string]$msg) {
    $ts = (Get-Date).ToString('HH:mm:ss')
    [Console]::Out.WriteLine("[$ts][SRD-SUPERVISOR] $msg")
}

function Stop-SrdViewerGracefully([System.Diagnostics.Process]$proc) {
    $trackedPids = New-Object System.Collections.Generic.HashSet[int]
    if ($proc) { [void]$trackedPids.Add($proc.Id) }

    $deadline = (Get-Date).AddSeconds(7)
    $lastCloseSent = [datetime]::MinValue
    while ((Get-Date) -lt $deadline) {
        $viewerWins = [SrdSupervisorNative]::FindWindowsContainingTitle('SAIVerse Spatial Reality Display Viewer')
        foreach ($w in $viewerWins) {
            if ($w.Pid -gt 0) { [void]$trackedPids.Add([int]$w.Pid) }
        }

        if (((Get-Date) - $lastCloseSent).TotalMilliseconds -ge 1000) {
            # Send WM_CLOSE only to our viewer window(s) and tracked process — never touch unrelated Godot instances
            foreach ($w in $viewerWins) {
                [SrdSupervisorNative]::SendClose($w.Hwnd)
            }
            if ($proc -and -not $proc.HasExited) {
                try { $proc.CloseMainWindow() | Out-Null } catch {}
            }
            $lastCloseSent = Get-Date
        }

        $alive = $false
        if ($proc -and -not $proc.HasExited) { $alive = $true }
        foreach ($pidItem in $trackedPids) {
            if (Get-Process -Id $pidItem -ErrorAction SilentlyContinue) {
                $alive = $true
                break
            }
        }
        if (-not $alive) { break }
        Start-Sleep -Milliseconds 250
    }

    # Last-resort cleanup only for tracked viewer PID(s) that hung past graceful shutdown timeout
    $hungPids = @()
    foreach ($pidItem in $trackedPids) {
        $p = Get-Process -Id $pidItem -ErrorAction SilentlyContinue
        if ($p) { $hungPids += $p }
    }
    if ($hungPids.Count -gt 0) {
        Write-SupervisorLog "Graceful close timed out; terminating hung viewer pid(s): $(($hungPids | ForEach-Object { $_.Id }) -join ',')"
        foreach ($p in $hungPids) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
    if ($proc -and -not $proc.HasExited) {
        try { $proc.Kill() } catch {}
    }
    $xrDeadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $xrDeadline) {
        $xr = Get-Process -Name 'xr_runtime_server' -ErrorAction SilentlyContinue
        if (-not $xr) { break }
        Start-Sleep -Milliseconds 250
    }
}

function Test-StopRequested() {
    return ($StopSignalFile -and (Test-Path -LiteralPath $StopSignalFile))
}

function Wait-ForElfMn1Online([bool]$requireSettle) {
    $loggedWaiting = $false
    $seenSince = $null
    while ($true) {
        if (Test-StopRequested) {
            return $null
        }
        $mon = [SrdSupervisorNative]::FindElfMn1Monitor()
        if ($mon -ne $null) {
            if (-not $requireSettle) {
                return $mon
            }
            if ($seenSince -eq $null) {
                $seenSince = Get-Date
                Write-SupervisorLog "ELF-MN1 detected ($($mon.DeviceName) $($mon.Width)x$($mon.Height) at $($mon.Left),$($mon.Top)); waiting 3s for USB/display settle..."
            } elseif (((Get-Date) - $seenSince).TotalSeconds -ge 3.0) {
                return $mon
            }
        } else {
            if (-not $loggedWaiting) {
                $loggedWaiting = $true
                Write-SupervisorLog "Waiting for ELF-MN1 (SNY0879) to connect (skipping Stub mode on primary display)..."
            }
            $seenSince = $null
            $requireSettle = $true
        }
        Start-Sleep -Milliseconds 250
    }
}

$env:SRD_SUPERVISED = '1'
$restartTimes = New-Object System.Collections.Generic.List[datetime]
$needSettle = $false
$currentProc = $null

Write-SupervisorLog "Starting supervised ELF-MN1 viewer (auto-recovery on power-cycle/display-shift + F5 quick reset)."

try {
    while ($true) {
        if (Test-StopRequested) {
            Write-SupervisorLog "Stop signal received while idle. Exiting supervisor cleanly."
            break
        }

        $launchMon = Wait-ForElfMn1Online -requireSettle:$needSettle
        if ($launchMon -eq $null) {
            Write-SupervisorLog "Stop signal received while waiting for ELF-MN1. Exiting supervisor cleanly."
            break
        }
        $needSettle = $false

        # Ensure any previous xr_runtime_server finished releasing hardware before launch
        $xrWait = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $xrWait) {
            if (Test-StopRequested) { break }
            if (-not (Get-Process -Name 'xr_runtime_server' -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 250
        }
        if (Test-StopRequested) {
            Write-SupervisorLog "Stop signal received before launch. Exiting supervisor cleanly."
            break
        }

        Write-SupervisorLog "Launching Godot viewer for $($launchMon.DeviceName) rect=($($launchMon.Left),$($launchMon.Top),$($launchMon.Right),$($launchMon.Bottom))"
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $GodotExe
        $psi.Arguments = "--path `"$viewerDir`" --xr-mode on"
        $psi.UseShellExecute = $false
        $currentProc = [System.Diagnostics.Process]::Start($psi)

        $launchTime = Get-Date
        $launchMonKey = $launchMon.Key()
        $sawXrServer = $false
        $missingMonSec = 0.0
        $deadXrServerSec = 0.0
        $misalignedSec = 0.0
        $recoveryReason = $null
        $stopRequested = $false

        while (-not $currentProc.HasExited) {
            # Sleep 1000ms in 250ms slices so explicit stop signals take effect immediately
            for ($slice = 0; $slice -lt 4; $slice++) {
                if (Test-StopRequested) {
                    $stopRequested = $true
                    break
                }
                if ($currentProc.HasExited) { break }
                Start-Sleep -Milliseconds 250
            }
            if ($stopRequested -or $currentProc.HasExited) { break }

            $elapsed = ((Get-Date) - $launchTime).TotalSeconds
            $mon = [SrdSupervisorNative]::FindElfMn1Monitor()
            if ($mon -eq $null) {
                $missingMonSec += 1.0
                if ($missingMonSec -ge 1.0) {
                    $recoveryReason = 'elf_mn1_disconnected'
                    $needSettle = $true
                    break
                }
                continue
            } else {
                $missingMonSec = 0.0
            }

            if ($mon.Key() -ne $launchMonKey) {
                $recoveryReason = "display_layout_changed ($launchMonKey -> $($mon.Key()))"
                $needSettle = $true
                break
            }

            $xrAlive = [bool](Get-Process -Name 'xr_runtime_server' -ErrorAction SilentlyContinue)
            if ($xrAlive) {
                $sawXrServer = $true
                $deadXrServerSec = 0.0
            } elseif ($sawXrServer -and $elapsed -ge 8.0) {
                $deadXrServerSec += 1.0
                if ($deadXrServerSec -ge 2.0) {
                    $recoveryReason = 'xr_runtime_server_exited'
                    $needSettle = $true
                    break
                }
            }

            if ($elapsed -ge 8.0) {
                $srdWin = [SrdSupervisorNative]::FindWindowByExactTitle('OpenXR for SRD Display Window')
                if ($srdWin -ne $null) {
                    $dl = [Math]::Abs($srdWin.Left - $mon.Left)
                    $dt = [Math]::Abs($srdWin.Top - $mon.Top)
                    $dr = [Math]::Abs($srdWin.Right - $mon.Right)
                    $db = [Math]::Abs($srdWin.Bottom - $mon.Bottom)
                    if ($dl -gt 8 -or $dt -gt 8 -or $dr -gt 8 -or $db -gt 8) {
                        $misalignedSec += 1.0
                        if ($misalignedSec -ge 2.0) {
                            $recoveryReason = "srd_window_misaligned (win=$($srdWin.Left),$($srdWin.Top),$($srdWin.Right),$($srdWin.Bottom) expected=$($mon.Left),$($mon.Top),$($mon.Right),$($mon.Bottom))"
                            break
                        }
                    } else {
                        $misalignedSec = 0.0
                    }
                }
            }
        }

        if ($stopRequested) {
            Write-SupervisorLog "Stop signal received; closing viewer gracefully and exiting supervisor."
            Stop-SrdViewerGracefully -proc $currentProc
            $currentProc = $null
            break
        } elseif ($recoveryReason) {
            Write-SupervisorLog "Recovery triggered: $recoveryReason -> closing viewer cleanly and restarting..."
            Stop-SrdViewerGracefully -proc $currentProc
            $currentProc = $null
        } else {
            $code = $currentProc.ExitCode
            $currentProc = $null
            if ($code -eq 0) {
                Write-SupervisorLog "Viewer exited cleanly by user (exit 0). Stopping supervisor."
                break
            } elseif ($code -eq 42) {
                Write-SupervisorLog "Viewer requested clean restart (exit 42)."
                $needSettle = ([SrdSupervisorNative]::FindElfMn1Monitor() -eq $null)
            } else {
                Write-SupervisorLog "Viewer exited unexpectedly (exit $code); restarting..."
                $needSettle = $true
            }
        }

        # Gentle restart rate limiter (prevent tight loops if hardware is unstable)
        $now = Get-Date
        $restartTimes.Add($now)
        while ($restartTimes.Count -gt 0 -and ($now - $restartTimes[0]).TotalSeconds -gt 60) {
            $restartTimes.RemoveAt(0)
        }
        $delayMs = if ($restartTimes.Count -ge 4) { 5000 } else { 1500 }
        $delayEnd = (Get-Date).AddMilliseconds($delayMs)
        while ((Get-Date) -lt $delayEnd) {
            if (Test-StopRequested) { break }
            Start-Sleep -Milliseconds 250
        }
    }
} finally {
    if ($currentProc -and -not $currentProc.HasExited) {
        Write-SupervisorLog "Supervisor stopping; closing viewer gracefully..."
        Stop-SrdViewerGracefully -proc $currentProc
    }
    if ($StopSignalFile -and (Test-Path -LiteralPath $StopSignalFile)) {
        Remove-Item -LiteralPath $StopSignalFile -Force -ErrorAction SilentlyContinue
    }
}
