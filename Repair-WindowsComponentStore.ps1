<#PSScriptInfo

.VERSION 2.0.6

.GUID 7ffca9c9-f000-46dd-aa17-ec623e3a09ee

.AUTHOR waresoft

.COMPANYNAME waresoft

.COPYRIGHT Licensed under the MIT License — Copyright (c) 2026 Danny Wareham (waresoft / 2civics)

.TAGS PowerShell Windows Windows10 Windows11 SysAdmin Maintenance DISM SFC WinSxS SystemRepair Troubleshooting Automation FluentUI WPF

.LICENSEURI https://opensource.org/licenses/MIT

.PROJECTURI https://github.com/2civics/Component-Store-Maintenance

.RELEASENOTES
v2.0.6: 

- Now signed with Microsoft Azure Artifact Signing (Authenticode). No functional changes from the previous version.

v2.0.5:
- Fixed overlapping Minimize, Maximize, and Close buttons on Windows 11 by removing the WS_SYSMENU window style so DWM does not draw native caption buttons behind the custom Fluent title bar controls while Mica is active.

v2.0.4:
- Added explicit 100% completion snap and 1.5s cancellable transition state between ScanHealth -> RestoreHealth (Step 1a -> 1b) and AnalyzeComponentStore -> StartComponentCleanup (Step 3a -> 3b).
- Updated Hero and Step Card titles/badges to clearly indicate when analysis/scanning has finished and repair/cleanup is beginning.

v2.0.3:
- Fixed Set-BrushResource by updating existing XAML SolidColorBrush.Color in-place to prevent PowerShell PSObject wrapping inside ResourceDictionary.

v2.0.2:
- Fixed WPF XamlReader.Parse ControlTemplate storyboard targeting on RenderTransform (caused silent crash on launch).
- Added startup error dialog and %TEMP%\WinSxS-Maintenance-Error.log fallback so errors never fail silently.
- Removed unused System.Drawing and System.Windows.Forms assembly loads.

v2.0.1:
- Replaced non-ASCII characters in strings with pure ASCII so PowerShell 5.1 parses cleanly even when saved as UTF-8 without BOM.
- Switched live Windows theme/accent change detection to an HwndSource message hook on the UI thread.

v2.0.0:
- Upgraded to a zero-dependency Fluent Design WPF application matching Windows 10/11 native styling.

v1.0.0:
- Initial console release.

#>

<#
.SYNOPSIS
    Fluent Design GUI for Windows Component Store (WinSxS) Maintenance & Repair.

.DESCRIPTION
    A modern desktop interface for Windows 10 and 11's built-in system repair tools (DISM and SFC). With one click and zero terminal typing, it scans the Windows Component Store and core system files for corruption, repairs damage only when found, and safely cleans up superseded update files with live progress bars, Dark/Light themes, and log export.







.PARAMETER AutoStart
    Automatically begins the maintenance sequence upon opening the window.
#>

[CmdletBinding()]
param(
    [switch]$AutoStart
)

#region Auto-Elevation (PowerShell 5.1 & 7.x compatible)
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdmin) {
    if ([string]::IsNullOrEmpty($PSCommandPath)) {
        Write-Warning "This script must be run as Administrator. Please save the script to a .ps1 file or run from an elevated PowerShell session."
        return
    }

    $ExePath = if ($PSVersionTable.PSVersion.Major -ge 6) {
        (Get-Process -Id $PID).Path
    } else {
        Join-Path $PSHOME "powershell.exe"
    }

    $ArgList = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    if ($AutoStart) {
        $ArgList += " -AutoStart"
    }

    try {
        Start-Process -FilePath $ExePath -ArgumentList $ArgList -Verb RunAs
    } catch {
        Write-Warning "Elevation was cancelled or failed: $($_.Exception.Message)"
    }
    exit
}
#endregion

#region Ensure STA Thread for WPF (Handles MTA hosts like VS Code / PS7 MTA)
$script:AutoStartRequested = [bool]$AutoStart

$MainUiScript = {
    param([bool]$AutoStartFlag)

    try {
        Set-StrictMode -Version Latest
        $ErrorActionPreference = "Stop"

        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

        #region Inline C# Helpers (C# 5.0 syntax for 100% PS 5.1 & PS 7.x compatibility)
        if (-not ("FluentWinSxS.NativeMethods" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace FluentWinSxS
{
    [StructLayout(LayoutKind.Sequential)]
    public struct MARGINS
    {
        public int cxLeftWidth;
        public int cxRightWidth;
        public int cyTopHeight;
        public int cyBottomHeight;
    }

    public static class NativeMethods
    {
        public const int DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 = 19;
        public const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
        public const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
        public const int DWMWA_SYSTEMBACKDROP_TYPE = 38;
        public const int DWMWA_MICA_EFFECT = 1029;

        public const int DWMSBT_AUTO = 0;
        public const int DWMSBT_NONE = 1;
        public const int DWMSBT_MAINWINDOW = 2;
        public const int DWMSBT_TRANSIENTWINDOW = 3;
        public const int DWMSBT_TABBEDWINDOW = 4;

        [DllImport("dwmapi.dll", PreserveSig = true)]
        public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        [DllImport("dwmapi.dll", PreserveSig = true)]
        public static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS pMarInset);

        public const int GWL_STYLE = -16;
        public const int WS_SYSMENU = 0x00080000;
        public const uint SWP_NOSIZE = 0x0001;
        public const uint SWP_NOMOVE = 0x0002;
        public const uint SWP_NOZORDER = 0x0004;
        public const uint SWP_FRAMECHANGED = 0x0020;

        [DllImport("user32.dll", SetLastError = true)]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    }

    public sealed class ProcessOutputItem
    {
        public bool IsError;
        public string Line;

        public ProcessOutputItem(bool isError, string line)
        {
            IsError = isError;
            Line = line;
        }
    }

    public sealed class ProcessRunner
    {
        private Process _currentProcess;
        private readonly object _procLock = new object();
        private volatile bool _cancelRequested = false;

        public void RequestCancel()
        {
            _cancelRequested = true;
            lock (_procLock)
            {
                if (_currentProcess != null)
                {
                    try
                    {
                        if (!_currentProcess.HasExited)
                        {
                            _currentProcess.Kill();
                        }
                    }
                    catch { }
                }
            }
        }

        public bool IsCancelRequested
        {
            get { return _cancelRequested; }
        }

        public void ResetCancel()
        {
            _cancelRequested = false;
        }

        private static void ReadStreamLoop(StreamReader reader, bool isError, ConcurrentQueue<ProcessOutputItem> queue)
        {
            char[] buffer = new char[1024];
            StringBuilder sb = new StringBuilder();
            try
            {
                int read;
                while ((read = reader.Read(buffer, 0, buffer.Length)) > 0)
                {
                    for (int i = 0; i < read; i++)
                    {
                        char c = buffer[i];
                        if (c == '\r' || c == '\n')
                        {
                            if (sb.Length > 0)
                            {
                                queue.Enqueue(new ProcessOutputItem(isError, sb.ToString()));
                                sb.Length = 0;
                            }
                        }
                        else
                        {
                            sb.Append(c);
                        }
                    }
                }
                if (sb.Length > 0)
                {
                    queue.Enqueue(new ProcessOutputItem(isError, sb.ToString()));
                }
            }
            catch { }
        }

        public Process StartProcess(
            string fileName,
            string arguments,
            bool useUnicodeEncoding,
            ConcurrentQueue<ProcessOutputItem> outputQueue)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = fileName;
            psi.Arguments = arguments;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;

            if (useUnicodeEncoding)
            {
                psi.StandardOutputEncoding = Encoding.Unicode;
                psi.StandardErrorEncoding = Encoding.Unicode;
            }

            Process proc = new Process();
            proc.StartInfo = psi;

            lock (_procLock)
            {
                if (_cancelRequested)
                {
                    return null;
                }
                _currentProcess = proc;
            }

            proc.Start();

            Thread outThread = new Thread(delegate() { ReadStreamLoop(proc.StandardOutput, false, outputQueue); });
            outThread.IsBackground = true;
            outThread.Start();

            Thread errThread = new Thread(delegate() { ReadStreamLoop(proc.StandardError, true, outputQueue); });
            errThread.IsBackground = true;
            errThread.Start();

            return proc;
        }

        public void ClearCurrentProcess()
        {
            lock (_procLock)
            {
                _currentProcess = null;
            }
        }
    }
}
"@
        }
        #endregion

        #region Environment & Theme Helpers
        $OsBuild = [Environment]::OSVersion.Version.Build
        $IsWin11 = ($OsBuild -ge 22000)
        $SupportsMica22H2 = ($OsBuild -ge 22621)
        $PsBadgeText = if ($PSVersionTable.PSVersion.Major -ge 6) {
            "PS $($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)"
        } else {
            "PS 5.1"
        }
        $WinBadgeText = if ($IsWin11) { "Windows 11" } else { "Windows 10" }

        $SystemDir = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
            Join-Path $env:WINDIR "Sysnative"
        } else {
            Join-Path $env:WINDIR "System32"
        }
        $DismExePath = Join-Path $SystemDir "dism.exe"
        $SfcExePath = Join-Path $SystemDir "sfc.exe"

        function Get-WindowsSystemThemeIsDark {
            try {
                $key = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" -ErrorAction SilentlyContinue
                if ($null -ne $key -and $null -ne $key.AppsUseLightTheme) {
                    return ($key.AppsUseLightTheme -eq 0)
                }
            } catch { }
            return $false
        }

        function Get-WindowsTransparencyEnabled {
            try {
                $key = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" -ErrorAction SilentlyContinue
                if ($null -ne $key -and $null -ne $key.EnableTransparency) {
                    return ($key.EnableTransparency -eq 1)
                }
            } catch { }
            return $true
        }

        function Get-WindowsAccentColors {
            $result = @{
                LightAccent      = [System.Windows.Media.Color]::FromRgb(0, 95, 184)    # #005FB8
                LightAccentHover = [System.Windows.Media.Color]::FromRgb(25, 117, 197)  # #1975C5
                DarkAccent       = [System.Windows.Media.Color]::FromRgb(96, 205, 255)  # #60CDFF
                DarkAccentHover  = [System.Windows.Media.Color]::FromRgb(84, 185, 232)  # #54B9E8
            }
            try {
                $accentKey = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Accent" -ErrorAction SilentlyContinue
                if ($null -ne $accentKey -and $null -ne $accentKey.AccentPalette -and $accentKey.AccentPalette.Length -ge 24) {
                    [byte[]]$pal = $accentKey.AccentPalette
                    $darkAcc  = [System.Windows.Media.Color]::FromRgb($pal[4], $pal[5], $pal[6])
                    $darkHov  = [System.Windows.Media.Color]::FromRgb($pal[8], $pal[9], $pal[10])
                    $lightAcc = [System.Windows.Media.Color]::FromRgb($pal[16], $pal[17], $pal[18])
                    $lightHov = [System.Windows.Media.Color]::FromRgb($pal[12], $pal[13], $pal[14])

                    $darkLum  = (0.299 * $darkAcc.R + 0.587 * $darkAcc.G + 0.114 * $darkAcc.B)
                    $lightLum = (0.299 * $lightAcc.R + 0.587 * $lightAcc.G + 0.114 * $lightAcc.B)
                    if ($darkLum -ge 95) {
                        $result.DarkAccent = $darkAcc
                        $result.DarkAccentHover = $darkHov
                    }
                    if ($lightLum -le 185) {
                        $result.LightAccent = $lightAcc
                        $result.LightAccentHover = $lightHov
                    }
                }
            } catch { }
            return $result
        }

        function Get-ContrastForeground([System.Windows.Media.Color]$bgColor) {
            $lum = (0.299 * $bgColor.R + 0.587 * $bgColor.G + 0.114 * $bgColor.B) / 255.0
            if ($lum -gt 0.58) {
                return [System.Windows.Media.Color]::FromRgb(0, 0, 0)
            }
            return [System.Windows.Media.Color]::FromRgb(255, 255, 255)
        }

        function New-AppTaskbarIcon {
            try {
                $dv = New-Object System.Windows.Media.DrawingVisual
                $dc = $dv.RenderOpen()
                $grad = New-Object System.Windows.Media.LinearGradientBrush(
                    [System.Windows.Media.Color]::FromRgb(0, 120, 212),
                    [System.Windows.Media.Color]::FromRgb(0, 90, 158),
                    45
                )
                $dc.DrawRoundedRectangle($grad, $null, (New-Object System.Windows.Rect(4, 4, 56, 56)), 14, 14)

                $whiteBrush = [System.Windows.Media.Brushes]::White
                $pen = New-Object System.Windows.Media.Pen($whiteBrush, 4.2)
                $pen.StartLineCap = [System.Windows.Media.PenLineCap]::Round
                $pen.EndLineCap = [System.Windows.Media.PenLineCap]::Round
                $pen.LineJoin = [System.Windows.Media.PenLineJoin]::Round

                $shieldGeo = [System.Windows.Media.Geometry]::Parse("M 32,14 L 46,20 L 46,32 C 46,41 39.5,47.5 32,50 C 24.5,47.5 18,41 18,32 L 18,20 Z")
                $dc.DrawGeometry($null, $pen, $shieldGeo)
                $checkGeo = [System.Windows.Media.Geometry]::Parse("M 25.5,32.5 L 30,37 L 39,27")
                $dc.DrawGeometry($null, $pen, $checkGeo)
                $dc.Close()

                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(64, 64, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
                $rtb.Render($dv)
                return [System.Windows.Media.Imaging.BitmapFrame]::Create($rtb)
            } catch {
                return $null
            }
        }
        #endregion

        #region Fluent Design XAML Definition
        [string]$Xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Windows Component Store Maintenance"
        Width="860" Height="680"
        MinWidth="720" MinHeight="560"
        WindowStartupLocation="CenterScreen"
        WindowStyle="SingleBorderWindow"
        Background="Transparent"
        FontFamily="Segoe UI Variable Text, Segoe UI"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal"
        TextOptions.TextRenderingMode="ClearType">

    <WindowChrome.WindowChrome>
        <WindowChrome CaptionHeight="46"
                      ResizeBorderThickness="6"
                      GlassFrameThickness="-1"
                      CornerRadius="8"
                      UseAeroCaptionButtons="False"/>
    </WindowChrome.WindowChrome>

    <Window.Resources>
        <SolidColorBrush x:Key="WindowBgBrush" Color="#F3F3F3"/>
        <SolidColorBrush x:Key="CardBgBrush" Color="#CCFFFFFF"/>
        <SolidColorBrush x:Key="CardSubtleBgBrush" Color="#66FFFFFF"/>
        <SolidColorBrush x:Key="CardBorderBrush" Color="#18000000"/>
        <SolidColorBrush x:Key="DividerBrush" Color="#14000000"/>
        <SolidColorBrush x:Key="ControlBgBrush" Color="#B3FFFFFF"/>
        <SolidColorBrush x:Key="ControlHoverBrush" Color="#E6FFFFFF"/>
        <SolidColorBrush x:Key="ControlPressedBrush" Color="#88EBEBEB"/>
        <SolidColorBrush x:Key="ControlBorderBrush" Color="#22000000"/>
        <SolidColorBrush x:Key="SubtleHoverBrush" Color="#0F000000"/>
        <SolidColorBrush x:Key="TextPrimaryBrush" Color="#1A1A1A"/>
        <SolidColorBrush x:Key="TextSecondaryBrush" Color="#5E5E5E"/>
        <SolidColorBrush x:Key="TextMutedBrush" Color="#8A8A8A"/>
        <SolidColorBrush x:Key="AccentBrush" Color="#005FB8"/>
        <SolidColorBrush x:Key="AccentHoverBrush" Color="#1975C5"/>
        <SolidColorBrush x:Key="AccentTextBrush" Color="#FFFFFF"/>
        <SolidColorBrush x:Key="AccentSubtleBgBrush" Color="#18005FB8"/>
        <SolidColorBrush x:Key="ProgressTrackBrush" Color="#1F000000"/>
        <SolidColorBrush x:Key="LogBgBrush" Color="#CCFAFAFA"/>
        <SolidColorBrush x:Key="SuccessBrush" Color="#0F7B0F"/>
        <SolidColorBrush x:Key="SuccessBgBrush" Color="#1A0F7B0F"/>
        <SolidColorBrush x:Key="WarningBrush" Color="#9D5D00"/>
        <SolidColorBrush x:Key="WarningBgBrush" Color="#1A9D5D00"/>
        <SolidColorBrush x:Key="DangerBrush" Color="#C42B1C"/>
        <SolidColorBrush x:Key="DangerBgBrush" Color="#1AC42B1C"/>
        <SolidColorBrush x:Key="ScrollThumbBrush" Color="#4D808080"/>
        <SolidColorBrush x:Key="ThemeSwitchTrackBrush" Color="#14000000"/>
        <SolidColorBrush x:Key="ThemeSwitchActiveBrush" Color="#FFFFFF"/>

        <Style x:Key="FluentPrimaryButton" TargetType="Button">
            <Setter Property="Background" Value="{DynamicResource AccentBrush}"/>
            <Setter Property="Foreground" Value="{DynamicResource AccentTextBrush}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="BorderBrush" Value="#26FFFFFF"/>
            <Setter Property="Padding" Value="18,8"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="RootBorder"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="5"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="RootBorder" Property="Background" Value="{DynamicResource AccentHoverBrush}"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="RootBorder" Property="Opacity" Value="0.88"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="RootBorder" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="FluentSecondaryButton" TargetType="Button">
            <Setter Property="Background" Value="{DynamicResource ControlBgBrush}"/>
            <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="BorderBrush" Value="{DynamicResource ControlBorderBrush}"/>
            <Setter Property="Padding" Value="14,7"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="Normal"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="RootBorder"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="5"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="RootBorder" Property="Background" Value="{DynamicResource ControlHoverBrush}"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="RootBorder" Property="Background" Value="{DynamicResource ControlPressedBrush}"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="RootBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="FluentSubtleButton" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="{DynamicResource TextSecondaryBrush}"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="10,5"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="RootBorder"
                                Background="{TemplateBinding Background}"
                                CornerRadius="4"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="RootBorder" Property="Background" Value="{DynamicResource SubtleHoverBrush}"/>
                                <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="RootBorder" Property="Opacity" Value="0.75"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="RootBorder" Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CaptionButtonStyle" TargetType="Button">
            <Setter Property="Width" Value="46"/>
            <Setter Property="Height" Value="34"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FontFamily" Value="Segoe Fluent Icons, Segoe MDL2 Assets"/>
            <Setter Property="FontSize" Value="10"/>
            <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bg" Background="{TemplateBinding Background}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bg" Property="Background" Value="{DynamicResource SubtleHoverBrush}"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bg" Property="Opacity" Value="0.7"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CloseCaptionButtonStyle" TargetType="Button" BasedOn="{StaticResource CaptionButtonStyle}">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bg" Background="{TemplateBinding Background}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bg" Property="Background" Value="#C42B1C"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bg" Property="Background" Value="#A52418"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ThemeSegmentRadio" TargetType="RadioButton">
            <Setter Property="Foreground" Value="{DynamicResource TextSecondaryBrush}"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Padding" Value="8,3"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RadioButton">
                        <Border x:Name="Pill"
                                Background="Transparent"
                                CornerRadius="4"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
                            </Trigger>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Pill" Property="Background" Value="{DynamicResource ThemeSwitchActiveBrush}"/>
                                <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
                                <Setter Property="FontWeight" Value="SemiBold"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="FluentProgressBar" TargetType="ProgressBar">
            <Setter Property="Height" Value="6"/>
            <Setter Property="Background" Value="{DynamicResource ProgressTrackBrush}"/>
            <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
            <Setter Property="Minimum" Value="0"/>
            <Setter Property="Maximum" Value="100"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ProgressBar">
                        <Grid x:Name="TemplateRoot" SnapsToDevicePixels="True">
                            <Border x:Name="PART_Track"
                                    Background="{TemplateBinding Background}"
                                    CornerRadius="3"
                                    ClipToBounds="True">
                                <Grid>
                                    <Border x:Name="PART_Indicator"
                                            HorizontalAlignment="Left"
                                            Background="{TemplateBinding Foreground}"
                                            CornerRadius="3"/>
                                    <Border x:Name="IndeterminatePill"
                                            Width="130"
                                            HorizontalAlignment="Left"
                                            Background="{TemplateBinding Foreground}"
                                            CornerRadius="3"
                                            Visibility="Collapsed">
                                        <Border.RenderTransform>
                                            <TranslateTransform X="-140"/>
                                        </Border.RenderTransform>
                                    </Border>
                                </Grid>
                            </Border>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsIndeterminate" Value="True">
                                <Setter TargetName="PART_Indicator" Property="Visibility" Value="Collapsed"/>
                                <Setter TargetName="IndeterminatePill" Property="Visibility" Value="Visible"/>
                                <Trigger.EnterActions>
                                    <BeginStoryboard x:Name="IndeterminateStoryboard">
                                        <Storyboard RepeatBehavior="Forever">
                                            <DoubleAnimation Storyboard.TargetName="IndeterminatePill"
                                                             Storyboard.TargetProperty="(UIElement.RenderTransform).(TranslateTransform.X)"
                                                             From="-140" To="860"
                                                             Duration="0:0:1.45">
                                                <DoubleAnimation.EasingFunction>
                                                    <SineEase EasingMode="EaseInOut"/>
                                                </DoubleAnimation.EasingFunction>
                                            </DoubleAnimation>
                                        </Storyboard>
                                    </BeginStoryboard>
                                </Trigger.EnterActions>
                                <Trigger.ExitActions>
                                    <StopStoryboard BeginStoryboardName="IndeterminateStoryboard"/>
                                </Trigger.ExitActions>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="FluentMiniProgressBar" TargetType="ProgressBar" BasedOn="{StaticResource FluentProgressBar}">
            <Setter Property="Height" Value="3"/>
        </Style>

        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="8"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="Transparent">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Border Background="{DynamicResource ScrollThumbBrush}"
                                                        CornerRadius="3"
                                                        Margin="2,2,2,2"/>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="FluentExpanderStyle" TargetType="Expander">
            <Setter Property="Foreground" Value="{DynamicResource TextPrimaryBrush}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Expander">
                        <Border Background="{DynamicResource CardBgBrush}"
                                BorderBrush="{DynamicResource CardBorderBrush}"
                                BorderThickness="1"
                                CornerRadius="8">
                            <Grid>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                </Grid.RowDefinitions>
                                <ToggleButton x:Name="HeaderSite"
                                              Grid.Row="0"
                                              IsChecked="{Binding IsExpanded, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"
                                              Background="Transparent"
                                              BorderThickness="0"
                                              Padding="14,10"
                                              HorizontalContentAlignment="Stretch"
                                              Cursor="Hand">
                                    <ToggleButton.Template>
                                        <ControlTemplate TargetType="ToggleButton">
                                            <Border x:Name="HdrBg"
                                                    Background="Transparent"
                                                    CornerRadius="8"
                                                    Padding="{TemplateBinding Padding}">
                                                <Grid>
                                                    <Grid.ColumnDefinitions>
                                                        <ColumnDefinition Width="*"/>
                                                        <ColumnDefinition Width="Auto"/>
                                                    </Grid.ColumnDefinitions>
                                                    <ContentPresenter Grid.Column="0" VerticalAlignment="Center"/>
                                                    <TextBlock x:Name="Chevron"
                                                               Grid.Column="1"
                                                               Text="&#xE70D;"
                                                               FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                                               FontSize="11"
                                                               Foreground="{DynamicResource TextSecondaryBrush}"
                                                               VerticalAlignment="Center"
                                                               Margin="10,0,2,0"
                                                               RenderTransformOrigin="0.5,0.5">
                                                        <TextBlock.RenderTransform>
                                                            <RotateTransform Angle="0"/>
                                                        </TextBlock.RenderTransform>
                                                    </TextBlock>
                                                </Grid>
                                            </Border>
                                            <ControlTemplate.Triggers>
                                                <Trigger Property="IsMouseOver" Value="True">
                                                    <Setter TargetName="HdrBg" Property="Background" Value="{DynamicResource SubtleHoverBrush}"/>
                                                </Trigger>
                                                <Trigger Property="IsChecked" Value="True">
                                                    <Setter TargetName="Chevron" Property="RenderTransform">
                                                        <Setter.Value>
                                                            <RotateTransform Angle="180"/>
                                                        </Setter.Value>
                                                    </Setter>
                                                </Trigger>
                                            </ControlTemplate.Triggers>
                                        </ControlTemplate>
                                    </ToggleButton.Template>
                                    <ContentPresenter ContentSource="Header"/>
                                </ToggleButton>
                                <ContentPresenter x:Name="ExpandSite"
                                                  Grid.Row="1"
                                                  Visibility="Collapsed"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsExpanded" Value="True">
                                <Setter TargetName="ExpandSite" Property="Visibility" Value="Visible"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <!-- Root Surface -->
    <Border x:Name="RootSurface" Background="{DynamicResource WindowBgBrush}">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="46"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <!-- Custom Fluent Title Bar -->
            <Grid Grid.Row="0" Margin="16,0,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                    <Border Width="24" Height="24" CornerRadius="6" Background="{DynamicResource AccentBrush}" Margin="0,0,10,0">
                        <TextBlock Text="&#xEA18;"
                                   FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                   FontSize="13"
                                   Foreground="{DynamicResource AccentTextBrush}"
                                   HorizontalAlignment="Center"
                                   VerticalAlignment="Center"/>
                    </Border>
                    <TextBlock Text="Component Store Maintenance"
                               FontFamily="Segoe UI Variable Text, Segoe UI"
                               FontSize="13"
                               FontWeight="SemiBold"
                               Foreground="{DynamicResource TextPrimaryBrush}"
                               VerticalAlignment="Center"/>

                    <Border Background="{DynamicResource SuccessBgBrush}"
                            CornerRadius="4"
                            Padding="7,2"
                            Margin="10,0,0,0"
                            VerticalAlignment="Center">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE72E;"
                                       FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                       FontSize="10"
                                       Foreground="{DynamicResource SuccessBrush}"
                                       VerticalAlignment="Center"
                                       Margin="0,0,4,0"/>
                            <TextBlock Text="Administrator"
                                       FontSize="11"
                                       FontWeight="SemiBold"
                                       Foreground="{DynamicResource SuccessBrush}"
                                       VerticalAlignment="Center"/>
                        </StackPanel>
                    </Border>

                    <Border Background="{DynamicResource CardSubtleBgBrush}"
                            BorderBrush="{DynamicResource CardBorderBrush}"
                            BorderThickness="1"
                            CornerRadius="4"
                            Padding="7,2"
                            Margin="6,0,0,0"
                            VerticalAlignment="Center">
                        <TextBlock x:Name="EnvBadgeText"
                                   Text="Windows | PowerShell"
                                   FontSize="11"
                                   Foreground="{DynamicResource TextSecondaryBrush}"
                                   VerticalAlignment="Center"/>
                    </Border>
                </StackPanel>

                <!-- Theme Switcher Pill (Auto / Light / Dark) -->
                <Border Grid.Column="1"
                        Background="{DynamicResource ThemeSwitchTrackBrush}"
                        CornerRadius="6"
                        Padding="3"
                        Margin="0,0,12,0"
                        VerticalAlignment="Center"
                        WindowChrome.IsHitTestVisibleInChrome="True">
                    <StackPanel Orientation="Horizontal">
                        <RadioButton x:Name="ThemeAutoRadio" GroupName="ThemeMode" Style="{StaticResource ThemeSegmentRadio}" IsChecked="True" ToolTip="Follow Windows Dark/Light Mode">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE790;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,4,0"/>
                                <TextBlock Text="Auto" VerticalAlignment="Center"/>
                            </StackPanel>
                        </RadioButton>
                        <RadioButton x:Name="ThemeLightRadio" GroupName="ThemeMode" Style="{StaticResource ThemeSegmentRadio}" ToolTip="Force Light Mode">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE706;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,4,0"/>
                                <TextBlock Text="Light" VerticalAlignment="Center"/>
                            </StackPanel>
                        </RadioButton>
                        <RadioButton x:Name="ThemeDarkRadio" GroupName="ThemeMode" Style="{StaticResource ThemeSegmentRadio}" ToolTip="Force Dark Mode">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE708;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,4,0"/>
                                <TextBlock Text="Dark" VerticalAlignment="Center"/>
                            </StackPanel>
                        </RadioButton>
                    </StackPanel>
                </Border>

                <!-- Native-Style Fluent Window Caption Buttons -->
                <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Top">
                    <Button x:Name="MinButton" Content="&#xE921;" Style="{StaticResource CaptionButtonStyle}" ToolTip="Minimize"/>
                    <Button x:Name="MaxButton" Content="&#xE922;" Style="{StaticResource CaptionButtonStyle}" ToolTip="Maximize"/>
                    <Button x:Name="CloseCaptionButton" Content="&#xE8BB;" Style="{StaticResource CloseCaptionButtonStyle}" ToolTip="Close"/>
                </StackPanel>
            </Grid>

            <!-- Main Content Area -->
            <Grid Grid.Row="1" Margin="22,8,22,12">
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>

                <!-- Hero Progress & Status Card -->
                <Border Grid.Row="0"
                        Background="{DynamicResource CardBgBrush}"
                        BorderBrush="{DynamicResource CardBorderBrush}"
                        BorderThickness="1"
                        CornerRadius="8"
                        Padding="18,16"
                        Margin="0,0,0,12">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>

                        <Grid Grid.Row="0" Margin="0,0,0,14">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>

                            <Border x:Name="HeroIconBadge"
                                    Grid.Column="0"
                                    Width="44" Height="44"
                                    CornerRadius="22"
                                    Background="{DynamicResource AccentSubtleBgBrush}"
                                    Margin="0,0,14,0"
                                    VerticalAlignment="Center">
                                <Grid>
                                    <TextBlock x:Name="HeroIconGlyph"
                                               Text="&#xE90F;"
                                               FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                               FontSize="20"
                                               Foreground="{DynamicResource AccentBrush}"
                                               HorizontalAlignment="Center"
                                               VerticalAlignment="Center"/>
                                    <Path x:Name="HeroSpinner"
                                          Width="40" Height="40"
                                          Stroke="{DynamicResource AccentBrush}"
                                          StrokeThickness="2.5"
                                          StrokeStartLineCap="Round"
                                          StrokeEndLineCap="Round"
                                          Visibility="Collapsed"
                                          Data="M 20,2 A 18,18 0 0 1 38,20"
                                          RenderTransformOrigin="0.5,0.5">
                                        <Path.RenderTransform>
                                            <RotateTransform Angle="0"/>
                                        </Path.RenderTransform>
                                        <Path.Triggers>
                                            <EventTrigger RoutedEvent="FrameworkElement.Loaded">
                                                <BeginStoryboard>
                                                    <Storyboard RepeatBehavior="Forever">
                                                        <DoubleAnimation Storyboard.TargetName="HeroSpinner"
                                                                         Storyboard.TargetProperty="(UIElement.RenderTransform).(RotateTransform.Angle)"
                                                                         From="0" To="360"
                                                                         Duration="0:0:1.0"/>
                                                    </Storyboard>
                                                </BeginStoryboard>
                                            </EventTrigger>
                                        </Path.Triggers>
                                    </Path>
                                </Grid>
                            </Border>

                            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                <TextBlock x:Name="HeroTitle"
                                           Text="Ready for System Maintenance"
                                           FontFamily="Segoe UI Variable Display, Segoe UI"
                                           FontSize="18"
                                           FontWeight="SemiBold"
                                           Foreground="{DynamicResource TextPrimaryBrush}"
                                           TextTrimming="CharacterEllipsis"/>
                                <TextBlock x:Name="HeroSubtitle"
                                           Text="Scans WinSxS health, verifies protected files with SFC, and cleans up superseded components if needed."
                                           FontSize="12.5"
                                           Foreground="{DynamicResource TextSecondaryBrush}"
                                           Margin="0,2,0,0"
                                           TextTrimming="CharacterEllipsis"/>
                            </StackPanel>

                            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center" Margin="14,0,0,0">
                                <Border Background="{DynamicResource CardSubtleBgBrush}"
                                        BorderBrush="{DynamicResource CardBorderBrush}"
                                        BorderThickness="1"
                                        CornerRadius="5"
                                        Padding="9,4"
                                        Margin="0,0,12,0"
                                        VerticalAlignment="Center">
                                    <StackPanel Orientation="Horizontal">
                                        <TextBlock Text="&#xE916;"
                                                   FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                                   FontSize="11"
                                                   Foreground="{DynamicResource TextSecondaryBrush}"
                                                   VerticalAlignment="Center"
                                                   Margin="0,0,5,0"/>
                                        <TextBlock x:Name="ElapsedText"
                                                   Text="00:00"
                                                   FontFamily="Cascadia Mono, Consolas"
                                                   FontSize="12"
                                                   Foreground="{DynamicResource TextPrimaryBrush}"
                                                   VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Border>
                                <TextBlock x:Name="HeroPercentText"
                                           Text="0%"
                                           FontFamily="Segoe UI Variable Display, Segoe UI"
                                           FontSize="22"
                                           FontWeight="SemiBold"
                                           Foreground="{DynamicResource TextPrimaryBrush}"
                                           MinWidth="64"
                                           TextAlignment="Right"
                                           VerticalAlignment="Center"/>
                            </StackPanel>
                        </Grid>

                        <ProgressBar x:Name="MainProgressBar"
                                     Grid.Row="1"
                                     Style="{StaticResource FluentProgressBar}"
                                     Value="0"
                                     Maximum="100"
                                     Margin="0,0,0,10"/>

                        <Grid Grid.Row="2">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>

                            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                                <TextBlock Text="&#xE756;"
                                           FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets"
                                           FontSize="11"
                                           Foreground="{DynamicResource TextMutedBrush}"
                                           VerticalAlignment="Center"
                                           Margin="0,0,6,0"/>
                                <TextBlock x:Name="ActiveCommandText"
                                           Text="Idle - click Start Maintenance to begin"
                                           FontFamily="Cascadia Mono, Consolas"
                                           FontSize="11.5"
                                           Foreground="{DynamicResource TextSecondaryBrush}"
                                           TextTrimming="CharacterEllipsis"
                                           VerticalAlignment="Center"/>
                            </StackPanel>

                            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
                                <TextBlock x:Name="OverallStepLabel"
                                           Text="Step 0 of 3"
                                           FontSize="11.5"
                                           Foreground="{DynamicResource TextSecondaryBrush}"
                                           VerticalAlignment="Center"
                                           Margin="0,0,8,0"/>
                                <Ellipse x:Name="Dot1" Width="7" Height="7" Fill="{DynamicResource ProgressTrackBrush}" Margin="0,0,4,0"/>
                                <Ellipse x:Name="Dot2" Width="7" Height="7" Fill="{DynamicResource ProgressTrackBrush}" Margin="0,0,4,0"/>
                                <Ellipse x:Name="Dot3" Width="7" Height="7" Fill="{DynamicResource ProgressTrackBrush}"/>
                            </StackPanel>
                        </Grid>
                    </Grid>
                </Border>

                <!-- 3-Step Maintenance Pipeline Cards -->
                <StackPanel Grid.Row="1" Margin="0,0,0,12">
                    <!-- Step 1 Card -->
                    <Border x:Name="Step1Card"
                            Background="{DynamicResource CardBgBrush}"
                            BorderBrush="{DynamicResource CardBorderBrush}"
                            BorderThickness="1"
                            CornerRadius="8"
                            ClipToBounds="True"
                            Margin="0,0,0,8">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>
                            <Grid Grid.Row="0" Margin="16,12">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>

                                <Border x:Name="Step1IconBg" Grid.Column="0" Width="34" Height="34" CornerRadius="6" Background="{DynamicResource CardSubtleBgBrush}" Margin="0,0,12,0">
                                    <TextBlock x:Name="Step1Icon" Text="&#xE9F5;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="15" Foreground="{DynamicResource TextSecondaryBrush}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                </Border>

                                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                    <TextBlock Text="1. Component Store Health (DISM)" FontSize="13.5" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimaryBrush}"/>
                                    <TextBlock x:Name="Step1Sub" Text="Runs /ScanHealth - triggers /RestoreHealth only if corruption is detected" FontSize="12" Foreground="{DynamicResource TextSecondaryBrush}" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
                                </StackPanel>

                                <TextBlock x:Name="Step1Pct" Grid.Column="2" Text="" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="{DynamicResource AccentBrush}" FontWeight="SemiBold" VerticalAlignment="Center" Margin="10,0,10,0"/>

                                <Border x:Name="Step1Badge" Grid.Column="3" Background="{DynamicResource CardSubtleBgBrush}" CornerRadius="4" Padding="9,4" VerticalAlignment="Center">
                                    <TextBlock x:Name="Step1BadgeText" Text="Pending" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondaryBrush}"/>
                                </Border>
                            </Grid>
                            <ProgressBar x:Name="Step1Progress" Grid.Row="1" Style="{StaticResource FluentMiniProgressBar}" Value="0" Visibility="Collapsed"/>
                        </Grid>
                    </Border>

                    <!-- Step 2 Card -->
                    <Border x:Name="Step2Card"
                            Background="{DynamicResource CardBgBrush}"
                            BorderBrush="{DynamicResource CardBorderBrush}"
                            BorderThickness="1"
                            CornerRadius="8"
                            ClipToBounds="True"
                            Margin="0,0,0,8">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>
                            <Grid Grid.Row="0" Margin="16,12">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>

                                <Border x:Name="Step2IconBg" Grid.Column="0" Width="34" Height="34" CornerRadius="6" Background="{DynamicResource CardSubtleBgBrush}" Margin="0,0,12,0">
                                    <TextBlock x:Name="Step2Icon" Text="&#xE770;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="15" Foreground="{DynamicResource TextSecondaryBrush}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                </Border>

                                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                    <TextBlock Text="2. System File Checker (SFC)" FontSize="13.5" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimaryBrush}"/>
                                    <TextBlock x:Name="Step2Sub" Text="Runs sfc /scannow - verifies and repairs protected Windows system files" FontSize="12" Foreground="{DynamicResource TextSecondaryBrush}" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
                                </StackPanel>

                                <TextBlock x:Name="Step2Pct" Grid.Column="2" Text="" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="{DynamicResource AccentBrush}" FontWeight="SemiBold" VerticalAlignment="Center" Margin="10,0,10,0"/>

                                <Border x:Name="Step2Badge" Grid.Column="3" Background="{DynamicResource CardSubtleBgBrush}" CornerRadius="4" Padding="9,4" VerticalAlignment="Center">
                                    <TextBlock x:Name="Step2BadgeText" Text="Pending" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondaryBrush}"/>
                                </Border>
                            </Grid>
                            <ProgressBar x:Name="Step2Progress" Grid.Row="1" Style="{StaticResource FluentMiniProgressBar}" Value="0" Visibility="Collapsed"/>
                        </Grid>
                    </Border>

                    <!-- Step 3 Card -->
                    <Border x:Name="Step3Card"
                            Background="{DynamicResource CardBgBrush}"
                            BorderBrush="{DynamicResource CardBorderBrush}"
                            BorderThickness="1"
                            CornerRadius="8"
                            ClipToBounds="True">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="Auto"/>
                            </Grid.RowDefinitions>
                            <Grid Grid.Row="0" Margin="16,12">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>

                                <Border x:Name="Step3IconBg" Grid.Column="0" Width="34" Height="34" CornerRadius="6" Background="{DynamicResource CardSubtleBgBrush}" Margin="0,0,12,0">
                                    <TextBlock x:Name="Step3Icon" Text="&#xE74D;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="15" Foreground="{DynamicResource TextSecondaryBrush}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                </Border>

                                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                    <TextBlock Text="3. Component Store Cleanup (DISM)" FontSize="13.5" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimaryBrush}"/>
                                    <TextBlock x:Name="Step3Sub" Text="Runs /AnalyzeComponentStore - triggers /StartComponentCleanup if recommended" FontSize="12" Foreground="{DynamicResource TextSecondaryBrush}" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
                                </StackPanel>

                                <TextBlock x:Name="Step3Pct" Grid.Column="2" Text="" FontFamily="Cascadia Mono, Consolas" FontSize="12" Foreground="{DynamicResource AccentBrush}" FontWeight="SemiBold" VerticalAlignment="Center" Margin="10,0,10,0"/>

                                <Border x:Name="Step3Badge" Grid.Column="3" Background="{DynamicResource CardSubtleBgBrush}" CornerRadius="4" Padding="9,4" VerticalAlignment="Center">
                                    <TextBlock x:Name="Step3BadgeText" Text="Pending" FontSize="11.5" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondaryBrush}"/>
                                </Border>
                            </Grid>
                            <ProgressBar x:Name="Step3Progress" Grid.Row="1" Style="{StaticResource FluentMiniProgressBar}" Value="0" Visibility="Collapsed"/>
                        </Grid>
                    </Border>
                </StackPanel>

                <!-- Expandable Live Command Output Drawer -->
                <Expander x:Name="OutputExpander"
                          Grid.Row="2"
                          Style="{StaticResource FluentExpanderStyle}"
                          IsExpanded="False"
                          VerticalAlignment="Stretch">
                    <Expander.Header>
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                                <TextBlock Text="&#xE756;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="13" Foreground="{DynamicResource TextSecondaryBrush}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                                <TextBlock Text="Live Command Output" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimaryBrush}" VerticalAlignment="Center"/>
                                <Border Background="{DynamicResource CardSubtleBgBrush}" CornerRadius="4" Padding="6,1" Margin="8,0,0,0" VerticalAlignment="Center">
                                    <TextBlock x:Name="LogCountText" Text="0 lines" FontSize="11" Foreground="{DynamicResource TextSecondaryBrush}"/>
                                </Border>
                            </StackPanel>
                            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                                <Button x:Name="CopyLogButton" Style="{StaticResource FluentSubtleButton}" Margin="0,0,4,0" ToolTip="Copy output to clipboard">
                                    <StackPanel Orientation="Horizontal">
                                        <TextBlock Text="&#xE8C8;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,5,0"/>
                                        <TextBlock x:Name="CopyLogLabel" Text="Copy" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="SaveLogButton" Style="{StaticResource FluentSubtleButton}" ToolTip="Save output to a log file">
                                    <StackPanel Orientation="Horizontal">
                                        <TextBlock Text="&#xE74E;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,5,0"/>
                                        <TextBlock Text="Save Log" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                            </StackPanel>
                        </Grid>
                    </Expander.Header>

                    <Border Margin="12,0,12,12"
                            Background="{DynamicResource LogBgBrush}"
                            BorderBrush="{DynamicResource CardBorderBrush}"
                            BorderThickness="1"
                            CornerRadius="6">
                        <TextBox x:Name="LogTextBox"
                                 IsReadOnly="True"
                                 Background="Transparent"
                                 BorderThickness="0"
                                 Foreground="{DynamicResource TextPrimaryBrush}"
                                 FontFamily="Cascadia Mono, Consolas"
                                 FontSize="11.5"
                                 Padding="10,8"
                                 TextWrapping="Wrap"
                                 AcceptsReturn="True"
                                 VerticalScrollBarVisibility="Auto"
                                 HorizontalScrollBarVisibility="Disabled"/>
                    </Border>
                </Expander>
            </Grid>

            <!-- Bottom Fluent Footer Bar -->
            <Border Grid.Row="2"
                    BorderBrush="{DynamicResource DividerBrush}"
                    BorderThickness="0,1,0,0"
                    Padding="22,12">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>

                    <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                        <Border x:Name="FooterNoticeBadge"
                                Visibility="Collapsed"
                                Background="{DynamicResource WarningBgBrush}"
                                CornerRadius="5"
                                Padding="10,5">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock x:Name="FooterNoticeIcon" Text="&#xE7BA;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="12" Foreground="{DynamicResource WarningBrush}" VerticalAlignment="Center" Margin="0,0,7,0"/>
                                <TextBlock x:Name="FooterNoticeText" Text="Repairs were made. Please restart your PC to finish applying fixes." FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource WarningBrush}" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                        <Button x:Name="RestartPcButton"
                                Visibility="Collapsed"
                                Style="{StaticResource FluentSecondaryButton}"
                                Margin="8,0,0,0"
                                Padding="12,5">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE777;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="12" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Restart PC" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                    </StackPanel>

                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="CancelButton"
                                Style="{StaticResource FluentSecondaryButton}"
                                Margin="0,0,8,0"
                                Visibility="Collapsed">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE711;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Cancel" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="StartButton"
                                Style="{StaticResource FluentPrimaryButton}"
                                Margin="0,0,8,0">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock x:Name="StartButtonIcon" Text="&#xE768;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" VerticalAlignment="Center" Margin="0,0,7,0"/>
                                <TextBlock x:Name="StartButtonText" Text="Start Maintenance" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="CloseButton"
                                Content="Close"
                                Style="{StaticResource FluentSecondaryButton}"/>
                    </StackPanel>
                </Grid>
            </Border>
        </Grid>
    </Border>
</Window>
"@
        #endregion

        # Parse XAML
        $Window = [System.Windows.Markup.XamlReader]::Parse($Xaml)
        $AppIcon = New-AppTaskbarIcon
        if ($null -ne $AppIcon) { $Window.Icon = $AppIcon }

        # Resolve named controls
        $Controls = @{}
        $ControlNames = @(
            "RootSurface", "EnvBadgeText",
            "ThemeAutoRadio", "ThemeLightRadio", "ThemeDarkRadio",
            "MinButton", "MaxButton", "CloseCaptionButton",
            "HeroIconBadge", "HeroIconGlyph", "HeroSpinner", "HeroTitle", "HeroSubtitle",
            "ElapsedText", "HeroPercentText", "MainProgressBar", "ActiveCommandText", "OverallStepLabel",
            "Dot1", "Dot2", "Dot3",
            "Step1Card", "Step1IconBg", "Step1Icon", "Step1Sub", "Step1Pct", "Step1Badge", "Step1BadgeText", "Step1Progress",
            "Step2Card", "Step2IconBg", "Step2Icon", "Step2Sub", "Step2Pct", "Step2Badge", "Step2BadgeText", "Step2Progress",
            "Step3Card", "Step3IconBg", "Step3Icon", "Step3Sub", "Step3Pct", "Step3Badge", "Step3BadgeText", "Step3Progress",
            "OutputExpander", "LogCountText", "CopyLogButton", "CopyLogLabel", "SaveLogButton", "LogTextBox",
            "FooterNoticeBadge", "FooterNoticeIcon", "FooterNoticeText", "RestartPcButton",
            "CancelButton", "StartButton", "StartButtonIcon", "StartButtonText", "CloseButton"
        )
        foreach ($name in $ControlNames) {
            $Controls[$name] = $Window.FindName($name)
        }
        $Controls["EnvBadgeText"].Text = "$WinBadgeText | $PsBadgeText"

        #region Theme & DWM Mica Engine
        $script:ThemePreference = "Auto"
        $script:MicaActive = $false
        $script:IsDarkTheme = $false
        $script:StepStates = @{ 1 = "Pending"; 2 = "Pending"; 3 = "Pending" }

        function Set-BrushResource([string]$key, [System.Windows.Media.Color]$color) {
            if ($Window.Resources.Contains($key)) {
                $existing = $Window.Resources[$key]
                if ($existing -is [System.Windows.Media.SolidColorBrush] -and -not $existing.IsFrozen) {
                    $existing.Color = $color
                    return
                }
            }
            $Window.Resources[$key] = [System.Windows.Media.SolidColorBrush]::new($color)
        }

        function Apply-DwmAttributes {
            param([bool]$UseDark)

            $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
            $hwnd = $helper.Handle
            if ($hwnd -ne [IntPtr]::Zero) {
                $style = [FluentWinSxS.NativeMethods]::GetWindowLong($hwnd, [FluentWinSxS.NativeMethods]::GWL_STYLE)
                $null = [FluentWinSxS.NativeMethods]::SetWindowLong($hwnd, [FluentWinSxS.NativeMethods]::GWL_STYLE, ($style -band (-bnot [FluentWinSxS.NativeMethods]::WS_SYSMENU)))
                $swpFlags = [FluentWinSxS.NativeMethods]::SWP_NOMOVE -bor [FluentWinSxS.NativeMethods]::SWP_NOSIZE -bor [FluentWinSxS.NativeMethods]::SWP_NOZORDER -bor [FluentWinSxS.NativeMethods]::SWP_FRAMECHANGED
                $null = [FluentWinSxS.NativeMethods]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, 0, 0, $swpFlags)
            }
            if ($hwnd -eq [IntPtr]::Zero) { return }

            $darkVal = if ($UseDark) { 1 } else { 0 }
            $hr = [FluentWinSxS.NativeMethods]::DwmSetWindowAttribute(
                $hwnd, [FluentWinSxS.NativeMethods]::DWMWA_USE_IMMERSIVE_DARK_MODE, [ref]$darkVal, 4
            )
            if ($hr -ne 0) {
                $null = [FluentWinSxS.NativeMethods]::DwmSetWindowAttribute(
                    $hwnd, [FluentWinSxS.NativeMethods]::DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1, [ref]$darkVal, 4
                )
            }

            if ($IsWin11) {
                $corner = 2
                $null = [FluentWinSxS.NativeMethods]::DwmSetWindowAttribute(
                    $hwnd, [FluentWinSxS.NativeMethods]::DWMWA_WINDOW_CORNER_PREFERENCE, [ref]$corner, 4
                )
            }
        }

        function Update-StepDotsAndActiveBrushes {
            $dots = @($null, $Controls["Dot1"], $Controls["Dot2"], $Controls["Dot3"])
            for ($i = 1; $i -le 3; $i++) {
                $state = $script:StepStates[$i]
                $brushKey = switch ($state) {
                    "Running" { "AccentBrush" }
                    "Success" { "SuccessBrush" }
                    "Warning" { "WarningBrush" }
                    "Error"   { "DangerBrush" }
                    default   { "ProgressTrackBrush" }
                }
                $dots[$i].SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, $brushKey)
            }
        }

        function Apply-Theme {
            $useDark = switch ($script:ThemePreference) {
                "Dark"  { $true }
                "Light" { $false }
                default { Get-WindowsSystemThemeIsDark }
            }
            $script:IsDarkTheme = $useDark
            $accents = Get-WindowsAccentColors

            if ($useDark) {
                $accent       = $accents.DarkAccent
                $accentHover  = $accents.DarkAccentHover
                $accentText   = Get-ContrastForeground $accent
                $accentSubtle = [System.Windows.Media.Color]::FromArgb(36, $accent.R, $accent.G, $accent.B)

                if ($script:MicaActive) {
                    Set-BrushResource "WindowBgBrush" ([System.Windows.Media.Color]::FromArgb(1, 0, 0, 0))
                    Set-BrushResource "CardBgBrush"   ([System.Windows.Media.Color]::FromArgb(16, 255, 255, 255))
                    Set-BrushResource "LogBgBrush"    ([System.Windows.Media.Color]::FromArgb(95, 16, 16, 16))
                } else {
                    Set-BrushResource "WindowBgBrush" ([System.Windows.Media.Color]::FromRgb(30, 30, 30))
                    Set-BrushResource "CardBgBrush"   ([System.Windows.Media.Color]::FromRgb(44, 44, 44))
                    Set-BrushResource "LogBgBrush"    ([System.Windows.Media.Color]::FromRgb(22, 22, 22))
                }

                Set-BrushResource "CardSubtleBgBrush"      ([System.Windows.Media.Color]::FromArgb(15, 255, 255, 255))
                Set-BrushResource "CardBorderBrush"        ([System.Windows.Media.Color]::FromArgb(24, 255, 255, 255))
                Set-BrushResource "DividerBrush"           ([System.Windows.Media.Color]::FromArgb(20, 255, 255, 255))
                Set-BrushResource "ControlBgBrush"         ([System.Windows.Media.Color]::FromArgb(20, 255, 255, 255))
                Set-BrushResource "ControlHoverBrush"      ([System.Windows.Media.Color]::FromArgb(32, 255, 255, 255))
                Set-BrushResource "ControlPressedBrush"    ([System.Windows.Media.Color]::FromArgb(12, 255, 255, 255))
                Set-BrushResource "ControlBorderBrush"     ([System.Windows.Media.Color]::FromArgb(28, 255, 255, 255))
                Set-BrushResource "SubtleHoverBrush"       ([System.Windows.Media.Color]::FromArgb(18, 255, 255, 255))
                Set-BrushResource "TextPrimaryBrush"       ([System.Windows.Media.Color]::FromRgb(255, 255, 255))
                Set-BrushResource "TextSecondaryBrush"     ([System.Windows.Media.Color]::FromArgb(190, 255, 255, 255))
                Set-BrushResource "TextMutedBrush"         ([System.Windows.Media.Color]::FromArgb(128, 255, 255, 255))
                Set-BrushResource "AccentBrush"            $accent
                Set-BrushResource "AccentHoverBrush"       $accentHover
                Set-BrushResource "AccentTextBrush"        $accentText
                Set-BrushResource "AccentSubtleBgBrush"    $accentSubtle
                Set-BrushResource "ProgressTrackBrush"     ([System.Windows.Media.Color]::FromArgb(42, 255, 255, 255))
                Set-BrushResource "SuccessBrush"           ([System.Windows.Media.Color]::FromRgb(108, 203, 95))
                Set-BrushResource "SuccessBgBrush"         ([System.Windows.Media.Color]::FromArgb(34, 108, 203, 95))
                Set-BrushResource "WarningBrush"           ([System.Windows.Media.Color]::FromRgb(252, 225, 0))
                Set-BrushResource "WarningBgBrush"         ([System.Windows.Media.Color]::FromArgb(30, 252, 225, 0))
                Set-BrushResource "DangerBrush"            ([System.Windows.Media.Color]::FromRgb(255, 153, 164))
                Set-BrushResource "DangerBgBrush"          ([System.Windows.Media.Color]::FromArgb(34, 255, 153, 164))
                Set-BrushResource "ScrollThumbBrush"       ([System.Windows.Media.Color]::FromArgb(90, 200, 200, 200))
                Set-BrushResource "ThemeSwitchTrackBrush"  ([System.Windows.Media.Color]::FromArgb(18, 255, 255, 255))
                Set-BrushResource "ThemeSwitchActiveBrush" ([System.Windows.Media.Color]::FromArgb(36, 255, 255, 255))
            } else {
                $accent       = $accents.LightAccent
                $accentHover  = $accents.LightAccentHover
                $accentText   = Get-ContrastForeground $accent
                $accentSubtle = [System.Windows.Media.Color]::FromArgb(26, $accent.R, $accent.G, $accent.B)

                if ($script:MicaActive) {
                    Set-BrushResource "WindowBgBrush" ([System.Windows.Media.Color]::FromArgb(1, 255, 255, 255))
                    Set-BrushResource "CardBgBrush"   ([System.Windows.Media.Color]::FromArgb(190, 255, 255, 255))
                    Set-BrushResource "LogBgBrush"    ([System.Windows.Media.Color]::FromArgb(200, 250, 250, 250))
                } else {
                    Set-BrushResource "WindowBgBrush" ([System.Windows.Media.Color]::FromRgb(243, 243, 243))
                    Set-BrushResource "CardBgBrush"   ([System.Windows.Media.Color]::FromRgb(255, 255, 255))
                    Set-BrushResource "LogBgBrush"    ([System.Windows.Media.Color]::FromRgb(250, 250, 250))
                }

                Set-BrushResource "CardSubtleBgBrush"      ([System.Windows.Media.Color]::FromArgb(14, 0, 0, 0))
                Set-BrushResource "CardBorderBrush"        ([System.Windows.Media.Color]::FromArgb(20, 0, 0, 0))
                Set-BrushResource "DividerBrush"           ([System.Windows.Media.Color]::FromArgb(18, 0, 0, 0))
                Set-BrushResource "ControlBgBrush"         ([System.Windows.Media.Color]::FromArgb(195, 255, 255, 255))
                Set-BrushResource "ControlHoverBrush"      ([System.Windows.Media.Color]::FromArgb(240, 255, 255, 255))
                Set-BrushResource "ControlPressedBrush"    ([System.Windows.Media.Color]::FromArgb(180, 240, 240, 240))
                Set-BrushResource "ControlBorderBrush"     ([System.Windows.Media.Color]::FromArgb(30, 0, 0, 0))
                Set-BrushResource "SubtleHoverBrush"       ([System.Windows.Media.Color]::FromArgb(13, 0, 0, 0))
                Set-BrushResource "TextPrimaryBrush"       ([System.Windows.Media.Color]::FromRgb(26, 26, 26))
                Set-BrushResource "TextSecondaryBrush"     ([System.Windows.Media.Color]::FromRgb(92, 92, 92))
                Set-BrushResource "TextMutedBrush"         ([System.Windows.Media.Color]::FromRgb(138, 138, 138))
                Set-BrushResource "AccentBrush"            $accent
                Set-BrushResource "AccentHoverBrush"       $accentHover
                Set-BrushResource "AccentTextBrush"        $accentText
                Set-BrushResource "AccentSubtleBgBrush"    $accentSubtle
                Set-BrushResource "ProgressTrackBrush"     ([System.Windows.Media.Color]::FromArgb(30, 0, 0, 0))
                Set-BrushResource "SuccessBrush"           ([System.Windows.Media.Color]::FromRgb(15, 123, 15))
                Set-BrushResource "SuccessBgBrush"         ([System.Windows.Media.Color]::FromArgb(24, 15, 123, 15))
                Set-BrushResource "WarningBrush"           ([System.Windows.Media.Color]::FromRgb(157, 93, 0))
                Set-BrushResource "WarningBgBrush"         ([System.Windows.Media.Color]::FromArgb(26, 157, 93, 0))
                Set-BrushResource "DangerBrush"            ([System.Windows.Media.Color]::FromRgb(196, 43, 28))
                Set-BrushResource "DangerBgBrush"          ([System.Windows.Media.Color]::FromArgb(24, 196, 43, 28))
                Set-BrushResource "ScrollThumbBrush"       ([System.Windows.Media.Color]::FromArgb(95, 110, 110, 110))
                Set-BrushResource "ThemeSwitchTrackBrush"  ([System.Windows.Media.Color]::FromArgb(16, 0, 0, 0))
                Set-BrushResource "ThemeSwitchActiveBrush" ([System.Windows.Media.Color]::FromRgb(255, 255, 255))
            }

            Apply-DwmAttributes -UseDark:$useDark
            Update-StepDotsAndActiveBrushes
        }

        function Initialize-WindowBackdrop {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
            $hwnd = $helper.Handle
            if ($hwnd -ne [IntPtr]::Zero) {
                $style = [FluentWinSxS.NativeMethods]::GetWindowLong($hwnd, [FluentWinSxS.NativeMethods]::GWL_STYLE)
                $null = [FluentWinSxS.NativeMethods]::SetWindowLong($hwnd, [FluentWinSxS.NativeMethods]::GWL_STYLE, ($style -band (-bnot [FluentWinSxS.NativeMethods]::WS_SYSMENU)))
                $swpFlags = [FluentWinSxS.NativeMethods]::SWP_NOMOVE -bor [FluentWinSxS.NativeMethods]::SWP_NOSIZE -bor [FluentWinSxS.NativeMethods]::SWP_NOZORDER -bor [FluentWinSxS.NativeMethods]::SWP_FRAMECHANGED
                $null = [FluentWinSxS.NativeMethods]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, 0, 0, $swpFlags)
            }
            $hwndSource = [System.Windows.Interop.HwndSource]::FromHwnd($hwnd)
            $transEnabled = Get-WindowsTransparencyEnabled

            if ($SupportsMica22H2 -and $transEnabled -and $null -ne $hwndSource) {
                $hwndSource.CompositionTarget.BackgroundColor = [System.Windows.Media.Colors]::Transparent
                $margins = New-Object FluentWinSxS.MARGINS
                $margins.cxLeftWidth = -1
                $margins.cxRightWidth = -1
                $margins.cyTopHeight = -1
                $margins.cyBottomHeight = -1
                $null = [FluentWinSxS.NativeMethods]::DwmExtendFrameIntoClientArea($hwnd, [ref]$margins)

                $backdrop = [FluentWinSxS.NativeMethods]::DWMSBT_MAINWINDOW
                $hr = [FluentWinSxS.NativeMethods]::DwmSetWindowAttribute(
                    $hwnd, [FluentWinSxS.NativeMethods]::DWMWA_SYSTEMBACKDROP_TYPE, [ref]$backdrop, 4
                )
                $script:MicaActive = ($hr -eq 0)
            } elseif ($IsWin11 -and $transEnabled -and $null -ne $hwndSource) {
                $hwndSource.CompositionTarget.BackgroundColor = [System.Windows.Media.Colors]::Transparent
                $margins = New-Object FluentWinSxS.MARGINS
                $margins.cxLeftWidth = -1; $margins.cxRightWidth = -1; $margins.cyTopHeight = -1; $margins.cyBottomHeight = -1
                $null = [FluentWinSxS.NativeMethods]::DwmExtendFrameIntoClientArea($hwnd, [ref]$margins)
                $micaOn = 1
                $hr = [FluentWinSxS.NativeMethods]::DwmSetWindowAttribute(
                    $hwnd, [FluentWinSxS.NativeMethods]::DWMWA_MICA_EFFECT, [ref]$micaOn, 4
                )
                $script:MicaActive = ($hr -eq 0)
            } else {
                $script:MicaActive = $false
            }

            if ($null -ne $hwndSource) {
                $wndProcHook = [System.Windows.Interop.HwndSourceHook]{
                    param([IntPtr]$h, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                    if ($msg -eq 0x001A -or $msg -eq 0x0320) {
                        if ($script:ThemePreference -eq "Auto") {
                            Apply-Theme
                        }
                    }
                    return [IntPtr]::Zero
                }
                $hwndSource.AddHook($wndProcHook)
            }
        }
        #endregion

        #region UI State Update Helpers
        $script:LogLines = New-Object System.Collections.Generic.List[string]
        $script:LogFlushNeeded = $false
        $script:Stopwatch = New-Object System.Diagnostics.Stopwatch
        $script:IsRunning = $false
        $script:CopiedResetAt = [DateTime]::MinValue

        function Add-LogMessage([string]$msg) {
            $ts = (Get-Date).ToString("HH:mm:ss")
            $script:LogLines.Add("[$ts] $msg")
            $script:LogFlushNeeded = $true
        }

        function Set-HeroState {
            param(
                [string]$State,
                [string]$Title,
                [string]$Subtitle
            )
            $Controls["HeroTitle"].Text = $Title
            $Controls["HeroSubtitle"].Text = $Subtitle

            $Controls["HeroSpinner"].Visibility = if ($State -eq "Running") { "Visible" } else { "Collapsed" }

            switch ($State) {
                "Running" {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xE90F
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "AccentSubtleBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "AccentBrush")
                }
                "Success" {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xE73E
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "SuccessBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "SuccessBrush")
                }
                "Warning" {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xE7BA
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "WarningBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "WarningBrush")
                }
                "Error" {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xEA39
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "DangerBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "DangerBrush")
                }
                "Cancelled" {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xE711
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "CardSubtleBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "TextSecondaryBrush")
                }
                default {
                    $Controls["HeroIconGlyph"].Text = [string][char]0xE90F
                    $Controls["HeroIconBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "AccentSubtleBgBrush")
                    $Controls["HeroIconGlyph"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "AccentBrush")
                }
            }
        }

        function Set-StepCardState {
            param(
                [int]$Step,
                [string]$State,
                [string]$BadgeText,
                [string]$SubText
            )
            $script:StepStates[$Step] = $State

            $card     = $Controls["Step${Step}Card"]
            $iconBg   = $Controls["Step${Step}IconBg"]
            $icon     = $Controls["Step${Step}Icon"]
            $sub      = $Controls["Step${Step}Sub"]
            $pct      = $Controls["Step${Step}Pct"]
            $badge    = $Controls["Step${Step}Badge"]
            $badgeTxt = $Controls["Step${Step}BadgeText"]
            $prog     = $Controls["Step${Step}Progress"]

            if (-not [string]::IsNullOrEmpty($SubText)) { $sub.Text = $SubText }
            if (-not [string]::IsNullOrEmpty($BadgeText)) { $badgeTxt.Text = $BadgeText }

            $defaultIcons = @{
                1 = ([string][char]0xE9F5)
                2 = ([string][char]0xE770)
                3 = ([string][char]0xE74D)
            }

            switch ($State) {
                "Running" {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "AccentBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "AccentSubtleBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "AccentBrush")
                    $icon.Text = $defaultIcons[$Step]
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "AccentSubtleBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "AccentBrush")
                    $prog.Visibility = "Visible"
                    $prog.IsIndeterminate = $true
                    $pct.Text = "..."
                }
                "Success" {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "CardBorderBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "SuccessBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "SuccessBrush")
                    $icon.Text = [string][char]0xE73E
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "SuccessBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "SuccessBrush")
                    $prog.IsIndeterminate = $false
                    $prog.Value = 100
                    $prog.Visibility = "Collapsed"
                    $pct.Text = ""
                }
                "Warning" {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "CardBorderBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "WarningBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "WarningBrush")
                    $icon.Text = [string][char]0xE7BA
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "WarningBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "WarningBrush")
                    $prog.IsIndeterminate = $false
                    $prog.Visibility = "Collapsed"
                    $pct.Text = ""
                }
                "Error" {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "CardBorderBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "DangerBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "DangerBrush")
                    $icon.Text = [string][char]0xEA39
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "DangerBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "DangerBrush")
                    $prog.IsIndeterminate = $false
                    $prog.Visibility = "Collapsed"
                    $pct.Text = ""
                }
                "Cancelled" {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "CardBorderBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "CardSubtleBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "TextMutedBrush")
                    $icon.Text = $defaultIcons[$Step]
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "CardSubtleBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "TextMutedBrush")
                    $prog.IsIndeterminate = $false
                    $prog.Visibility = "Collapsed"
                    $pct.Text = ""
                }
                default {
                    $card.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, "CardBorderBrush")
                    $iconBg.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "CardSubtleBgBrush")
                    $icon.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "TextSecondaryBrush")
                    $icon.Text = $defaultIcons[$Step]
                    $badge.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "CardSubtleBgBrush")
                    $badgeTxt.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "TextSecondaryBrush")
                    $prog.IsIndeterminate = $false
                    $prog.Value = 0
                    $prog.Visibility = "Collapsed"
                    $pct.Text = ""
                }
            }

            Update-StepDotsAndActiveBrushes
        }

        function Set-LiveProgress([int]$Step, [double]$Percent, [bool]$IsIndeterminate) {
            $mainBar = $Controls["MainProgressBar"]

            if ($IsIndeterminate) {
                $mainBar.IsIndeterminate = $true
                $Controls["HeroPercentText"].Text = "..."
                if ($Step -ge 1 -and $Step -le 3) {
                    $Controls["Step${Step}Progress"].IsIndeterminate = $true
                    $Controls["Step${Step}Pct"].Text = "..."
                }
            } else {
                $clamped = [Math]::Max(0.0, [Math]::Min(100.0, $Percent))
                $mainBar.IsIndeterminate = $false
                $mainBar.Value = $clamped
                $fmt = if (($clamped % 1) -eq 0) { "{0:0}%" -f $clamped } else { "{0:0.0}%" -f $clamped }
                $Controls["HeroPercentText"].Text = $fmt

                if ($Step -ge 1 -and $Step -le 3) {
                    $Controls["Step${Step}Progress"].IsIndeterminate = $false
                    $Controls["Step${Step}Progress"].Value = $clamped
                    $Controls["Step${Step}Pct"].Text = $fmt
                }
            }
        }
        #endregion

        #region Background Worker Sync State & Execution Engine
        $Sync = [hashtable]::Synchronized(@{
            UiQueue      = (New-Object "System.Collections.Concurrent.ConcurrentQueue[hashtable]")
            Runner       = (New-Object FluentWinSxS.ProcessRunner)
            DismPath     = $DismExePath
            SfcPath      = $SfcExePath
            WorkerPs     = $null
            WorkerHandle = $null
        })

        $WorkerScript = {
            param($Sync)

            function Send-Ui([hashtable]$Payload) {
                $Sync.UiQueue.Enqueue($Payload)
            }

            function Wait-CancellableMs([int]$Milliseconds) {
                $elapsed = 0
                while ($elapsed -lt $Milliseconds) {
                    if ($Sync.Runner.IsCancelRequested) {
                        throw (New-Object System.OperationCanceledException)
                    }
                    Start-Sleep -Milliseconds 100
                    $elapsed += 100
                }
            }

            function Invoke-StreamedCommand {
                param(
                    [int]$Step,
                    [string]$FilePath,
                    [string]$Arguments,
                    [bool]$IsUnicode,
                    [string]$DisplayCmd
                )

                Send-Ui @{ Type = "Command"; Text = $DisplayCmd }
                Send-Ui @{ Type = "Progress"; Step = $Step; Percent = 0.0; Indeterminate = $true }
                Send-Ui @{ Type = "Log"; Text = ">> $DisplayCmd" }

                $procQueue = New-Object "System.Collections.Concurrent.ConcurrentQueue[FluentWinSxS.ProcessOutputItem]"
                $proc = $Sync.Runner.StartProcess($FilePath, $Arguments, $IsUnicode, $procQueue)
                if ($null -eq $proc) {
                    return @{ ExitCode = -1; OutputText = ""; Cancelled = $true }
                }

                $collected = New-Object System.Collections.Generic.List[string]
                $lastLoggedPct = -1

                $drainQueue = {
                    $item = $null
                    while ($procQueue.TryDequeue([ref]$item)) {
                        $line = $item.Line
                        if ([string]::IsNullOrWhiteSpace($line)) { continue }

                        $trimmed = $line.Trim()

                        if ($trimmed -match '(\d+(?:[.,]\d+)?)\s*%') {
                            $numStr = $Matches[1].Replace(",", ".")
                            [double]$pct = 0.0
                            if ([double]::TryParse($numStr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pct)) {
                                Send-Ui @{ Type = "Progress"; Step = $Step; Percent = $pct; Indeterminate = $false }

                                if ($trimmed -match '^\[[=\s\d.,%]+?\]$') {
                                    continue
                                }
                                if ($trimmed -match '^Verification\s+\d+\s*%\s*complete') {
                                    $milestone = [int][Math]::Floor($pct)
                                    if (($milestone -eq 100 -or ($milestone % 25 -eq 0 -and $milestone -gt 0)) -and $milestone -ne $lastLoggedPct) {
                                        $lastLoggedPct = $milestone
                                        Send-Ui @{ Type = "Log"; Text = $trimmed }
                                    }
                                    $collected.Add($trimmed)
                                    continue
                                }
                            }
                        }

                        $collected.Add($trimmed)
                        if ($item.IsError) {
                            Send-Ui @{ Type = "Log"; Text = "[stderr] $trimmed" }
                        } else {
                            Send-Ui @{ Type = "Log"; Text = $trimmed }
                        }
                    }
                }

                while (-not $proc.HasExited) {
                    & $drainQueue
                    Start-Sleep -Milliseconds 60
                }
                $proc.WaitForExit()
                Start-Sleep -Milliseconds 80
                & $drainQueue

                $exitCode = $proc.ExitCode
                $Sync.Runner.ClearCurrentProcess()

                return @{
                    ExitCode   = $exitCode
                    OutputText = ($collected -join "`n")
                    Cancelled  = $Sync.Runner.IsCancelRequested
                }
            }

            $needsRestart = $false
            $hasWarnings = $false
            $hasErrors = $false
            $sfcSummary = "Verification completed"

            try {
                # ---------------- STEP 1: DISM ScanHealth / RestoreHealth ----------------
                Send-Ui @{ Type = "StepHeader"; Step = 1; HeroTitle = "Scanning Component Store Health..."; HeroSub = "Running DISM /ScanHealth to inspect WinSxS integrity." }
                Send-Ui @{ Type = "Step"; Step = 1; State = "Running"; Badge = "Scanning"; Sub = "Phase 1a: Running DISM /Online /Cleanup-Image /ScanHealth..." }
                Send-Ui @{ Type = "Log"; Text = "============================================================" }
                Send-Ui @{ Type = "Log"; Text = "[1/3] Step 1a: Scanning Component Store Health (DISM /ScanHealth)" }

                $resScan = Invoke-StreamedCommand -Step 1 -FilePath $Sync.DismPath `
                    -Arguments "/English /Online /Cleanup-Image /ScanHealth" -IsUnicode $false `
                    -DisplayCmd "dism.exe /English /Online /Cleanup-Image /ScanHealth"

                if ($resScan.Cancelled) { throw (New-Object System.OperationCanceledException) }

                # Snap ScanHealth cleanly to 100% when finished
                Send-Ui @{ Type = "Progress"; Step = 1; Percent = 100.0; Indeterminate = $false }

                if ($resScan.OutputText -match "No component store corruption detected") {
                    Send-Ui @{ Type = "Log"; Text = "[+] ScanHealth complete (100%). Component store is healthy - skipping RestoreHealth." }
                    Send-Ui @{ Type = "Step"; Step = 1; State = "Success"; Badge = "Healthy"; Sub = "ScanHealth complete: No corruption detected - RestoreHealth skipped" }
                } else {
                    Send-Ui @{ Type = "Log"; Text = "[!] ScanHealth complete (100%). Corruption or issues detected." }
                    Send-Ui @{ Type = "Log"; Text = "[!] Transitioning to Step 1b: Beginning DISM /RestoreHealth..." }
                    Send-Ui @{ Type = "StepHeader"; Step = 1; HeroTitle = "ScanHealth Complete - Starting Restore..."; HeroSub = "Corruption detected in component store. Preparing DISM /RestoreHealth..." }
                    Send-Ui @{ Type = "Step"; Step = 1; State = "Running"; Badge = "Issues Found"; Sub = "ScanHealth complete (100%) - issues found, starting RestoreHealth..." }
                    Send-Ui @{ Type = "Progress"; Step = 1; Percent = 100.0; Indeterminate = $false }

                    Wait-CancellableMs 1500

                    Send-Ui @{ Type = "StepHeader"; Step = 1; HeroTitle = "Restoring Component Store..."; HeroSub = "Running DISM /RestoreHealth to repair WinSxS (this may take several minutes)." }
                    Send-Ui @{ Type = "Step"; Step = 1; State = "Running"; Badge = "Repairing"; Sub = "Phase 1b: ScanHealth complete -> Running DISM /RestoreHealth..." }

                    $resRestore = Invoke-StreamedCommand -Step 1 -FilePath $Sync.DismPath `
                        -Arguments "/English /Online /Cleanup-Image /RestoreHealth" -IsUnicode $false `
                        -DisplayCmd "dism.exe /English /Online /Cleanup-Image /RestoreHealth"

                    if ($resRestore.Cancelled) { throw (New-Object System.OperationCanceledException) }
                    Send-Ui @{ Type = "Progress"; Step = 1; Percent = 100.0; Indeterminate = $false }

                    if ($resRestore.ExitCode -ne 0) {
                        $hasWarnings = $true
                        Send-Ui @{ Type = "Log"; Text = "[!] Warning: DISM RestoreHealth encountered an error (Code: $($resRestore.ExitCode))." }
                        Send-Ui @{ Type = "Log"; Text = "    You may need to specify a repair source (e.g. Windows ISO) or check your internet connection." }
                        Send-Ui @{ Type = "Step"; Step = 1; State = "Warning"; Badge = "Code $($resRestore.ExitCode)"; Sub = "RestoreHealth returned exit code $($resRestore.ExitCode) - see log" }
                    } else {
                        $needsRestart = $true
                        Send-Ui @{ Type = "Log"; Text = "[+] Component Store repair completed successfully." }
                        Send-Ui @{ Type = "Step"; Step = 1; State = "Success"; Badge = "Repaired"; Sub = "Component Store repaired successfully (Exit Code 0)" }
                    }
                }

                # ---------------- STEP 2: SFC /scannow ----------------
                Send-Ui @{ Type = "StepHeader"; Step = 2; HeroTitle = "Running System File Checker..."; HeroSub = "Verifying and repairing protected Windows system files via sfc /scannow." }
                Send-Ui @{ Type = "Step"; Step = 2; State = "Running"; Badge = "Verifying"; Sub = "Running sfc.exe /scannow..." }
                Send-Ui @{ Type = "Log"; Text = "============================================================" }
                Send-Ui @{ Type = "Log"; Text = "[2/3] Step 2: Running System File Checker (SFC)" }

                $resSfc = Invoke-StreamedCommand -Step 2 -FilePath $Sync.SfcPath `
                    -Arguments "/scannow" -IsUnicode $true `
                    -DisplayCmd "sfc.exe /scannow"

                if ($resSfc.Cancelled) { throw (New-Object System.OperationCanceledException) }
                Send-Ui @{ Type = "Progress"; Step = 2; Percent = 100.0; Indeterminate = $false }

                if ($resSfc.ExitCode -ne 0) {
                    $hasWarnings = $true
                    $sfcSummary = "SFC exited with code $($resSfc.ExitCode)"
                    Send-Ui @{ Type = "Log"; Text = "[!] Warning: SFC encountered an issue (Code: $($resSfc.ExitCode))." }
                    Send-Ui @{ Type = "Step"; Step = 2; State = "Warning"; Badge = "Code $($resSfc.ExitCode)"; Sub = "SFC finished with exit code $($resSfc.ExitCode) - check CBS.log" }
                } else {
                    if ($resSfc.OutputText -match "successfully repaired them") {
                        $needsRestart = $true
                        $sfcSummary = "Corrupt files found and repaired"
                        Send-Ui @{ Type = "Log"; Text = "[+] SFC found corrupt files and successfully repaired them." }
                        Send-Ui @{ Type = "Step"; Step = 2; State = "Success"; Badge = "Repaired"; Sub = "Corrupt system files found and successfully repaired" }
                    } elseif ($resSfc.OutputText -match "unable to fix some") {
                        $hasWarnings = $true
                        $needsRestart = $true
                        $sfcSummary = "Some corrupt files could not be repaired"
                        Send-Ui @{ Type = "Log"; Text = "[!] SFC found corrupt files but was unable to fix some of them. Review C:\Windows\Logs\CBS\CBS.log." }
                        Send-Ui @{ Type = "Step"; Step = 2; State = "Warning"; Badge = "Partial"; Sub = "Unable to fix some files - check CBS.log" }
                    } elseif ($resSfc.OutputText -match "did not find any integrity violations") {
                        $sfcSummary = "No integrity violations found"
                        Send-Ui @{ Type = "Log"; Text = "[+] Windows Resource Protection did not find any integrity violations." }
                        Send-Ui @{ Type = "Step"; Step = 2; State = "Success"; Badge = "Clean"; Sub = "No integrity violations detected" }
                    } else {
                        Send-Ui @{ Type = "Log"; Text = "[+] System File Checker completed successfully." }
                        Send-Ui @{ Type = "Step"; Step = 2; State = "Success"; Badge = "Done"; Sub = "System File Checker completed (Exit Code 0)" }
                    }
                }

                # ---------------- STEP 3: DISM AnalyzeComponentStore / StartComponentCleanup ----------------
                Send-Ui @{ Type = "StepHeader"; Step = 3; HeroTitle = "Analyzing Component Store..."; HeroSub = "Checking WinSxS for reclaimable packages via DISM /AnalyzeComponentStore." }
                Send-Ui @{ Type = "Step"; Step = 3; State = "Running"; Badge = "Analyzing"; Sub = "Phase 3a: Running DISM /AnalyzeComponentStore..." }
                Send-Ui @{ Type = "Log"; Text = "============================================================" }
                Send-Ui @{ Type = "Log"; Text = "[3/3] Step 3a: Analyzing Component Store for Cleanup (DISM /AnalyzeComponentStore)" }

                $resAnalyze = Invoke-StreamedCommand -Step 3 -FilePath $Sync.DismPath `
                    -Arguments "/English /Online /Cleanup-Image /AnalyzeComponentStore" -IsUnicode $false `
                    -DisplayCmd "dism.exe /English /Online /Cleanup-Image /AnalyzeComponentStore"

                if ($resAnalyze.Cancelled) { throw (New-Object System.OperationCanceledException) }

                # Snap AnalyzeComponentStore cleanly to 100% when finished
                Send-Ui @{ Type = "Progress"; Step = 3; Percent = 100.0; Indeterminate = $false }

                $reclaimableInfo = ""
                if ($resAnalyze.OutputText -match "Number of Reclaimable Packages\s*:\s*(\d+)") {
                    $reclaimableInfo = " ($($Matches[1]) reclaimable packages)"
                }

                if ($resAnalyze.OutputText -match "Cleanup Recommended\s*:\s*Yes") {
                    Send-Ui @{ Type = "Log"; Text = "[+] Analysis complete (100%)$reclaimableInfo. Cleanup is recommended." }
                    Send-Ui @{ Type = "Log"; Text = "[!] Transitioning to Step 3b: Beginning DISM /StartComponentCleanup..." }
                    Send-Ui @{ Type = "Log"; Text = "    Note: It is normal for DISM to jump directly to 100% after reaching 20% or 70%." }
                    Send-Ui @{ Type = "StepHeader"; Step = 3; HeroTitle = "Analysis Complete - Starting Cleanup..."; HeroSub = "Cleanup recommended$reclaimableInfo. Preparing DISM /StartComponentCleanup..." }
                    Send-Ui @{ Type = "Step"; Step = 3; State = "Running"; Badge = "Cleanup Needed"; Sub = "Analysis complete (100%)$reclaimableInfo - starting cleanup..." }
                    Send-Ui @{ Type = "Progress"; Step = 3; Percent = 100.0; Indeterminate = $false }

                    Wait-CancellableMs 1500

                    Send-Ui @{ Type = "StepHeader"; Step = 3; HeroTitle = "Cleaning Up Component Store..."; HeroSub = "Running DISM /StartComponentCleanup$reclaimableInfo (DISM often jumps to 100% after 20% or 70%)." }
                    Send-Ui @{ Type = "Step"; Step = 3; State = "Running"; Badge = "Cleaning"; Sub = "Phase 3b: Analysis complete -> Running /StartComponentCleanup$reclaimableInfo..." }

                    $resClean = Invoke-StreamedCommand -Step 3 -FilePath $Sync.DismPath `
                        -Arguments "/English /Online /Cleanup-Image /StartComponentCleanup" -IsUnicode $false `
                        -DisplayCmd "dism.exe /English /Online /Cleanup-Image /StartComponentCleanup"

                    if ($resClean.Cancelled) { throw (New-Object System.OperationCanceledException) }
                    Send-Ui @{ Type = "Progress"; Step = 3; Percent = 100.0; Indeterminate = $false }

                    if ($resClean.ExitCode -ne 0) {
                        $hasWarnings = $true
                        Send-Ui @{ Type = "Log"; Text = "[!] Warning: Component cleanup encountered an error (Code: $($resClean.ExitCode))." }
                        Send-Ui @{ Type = "Step"; Step = 3; State = "Warning"; Badge = "Code $($resClean.ExitCode)"; Sub = "Cleanup returned exit code $($resClean.ExitCode) - see log" }
                    } else {
                        Send-Ui @{ Type = "Log"; Text = "[+] Component Store cleanup completed successfully." }
                        Send-Ui @{ Type = "Step"; Step = 3; State = "Success"; Badge = "Cleaned"; Sub = "Superseded components cleaned up successfully" }
                    }
                } else {
                    Send-Ui @{ Type = "Log"; Text = "[+] Analysis complete (100%)$reclaimableInfo. Cleanup is not required - skipping cleanup." }
                    Send-Ui @{ Type = "Step"; Step = 3; State = "Success"; Badge = "Skipped"; Sub = "Analysis complete: Cleanup not required$reclaimableInfo" }
                }

                Send-Ui @{ Type = "Log"; Text = "============================================================" }
                Send-Ui @{ Type = "Log"; Text = "MAINTENANCE COMPLETE - SFC: $sfcSummary" }

                Send-Ui @{
                    Type         = "Completed"
                    NeedsRestart = $needsRestart
                    HasWarnings  = $hasWarnings
                    HasErrors    = $hasErrors
                    SfcSummary   = $sfcSummary
                }
            }
            catch [System.OperationCanceledException] {
                Send-Ui @{ Type = "Log"; Text = "[!] Maintenance cancelled by user." }
                Send-Ui @{ Type = "Cancelled" }
            }
            catch {
                Send-Ui @{ Type = "Log"; Text = "[ERROR] $($_.Exception.Message)" }
                Send-Ui @{ Type = "Failed"; ErrorMessage = $_.Exception.Message }
            }
        }

        function Start-MaintenanceRun {
            if ($script:IsRunning) { return }

            $script:IsRunning = $true
            $Sync.Runner.ResetCancel()
            $item = $null
            while ($Sync.UiQueue.TryDequeue([ref]$item)) { }

            $script:LogLines.Clear()
            $Controls["LogTextBox"].Clear()
            $Controls["LogCountText"].Text = "0 lines"
            $Controls["FooterNoticeBadge"].Visibility = "Collapsed"
            $Controls["RestartPcButton"].Visibility = "Collapsed"

            $Controls["StartButton"].IsEnabled = $false
            $Controls["StartButton"].Visibility = "Collapsed"
            $Controls["CancelButton"].Visibility = "Visible"
            $Controls["CancelButton"].IsEnabled = $true
            $Controls["CloseButton"].IsEnabled = $false

            Set-StepCardState -Step 1 -State "Pending" -BadgeText "Pending" -SubText "Runs /ScanHealth - triggers /RestoreHealth only if corruption is detected"
            Set-StepCardState -Step 2 -State "Pending" -BadgeText "Pending" -SubText "Runs sfc /scannow - verifies and repairs protected Windows system files"
            Set-StepCardState -Step 3 -State "Pending" -BadgeText "Pending" -SubText "Runs /AnalyzeComponentStore - triggers /StartComponentCleanup if recommended"

            Set-HeroState -State "Running" -Title "Starting Automated Maintenance..." -Subtitle "Initializing DISM & SFC diagnostics..."
            Set-LiveProgress -Step 0 -Percent 0 -IsIndeterminate $true
            $Controls["OverallStepLabel"].Text = "Step 1 of 3"

            $script:Stopwatch.Reset()
            $script:Stopwatch.Start()

            $ps = [powershell]::Create()
            $null = $ps.AddScript($WorkerScript).AddArgument($Sync)
            $Sync.WorkerPs = $ps
            $Sync.WorkerHandle = $ps.BeginInvoke()
        }

        function Cleanup-Worker {
            if ($null -ne $Sync.WorkerPs) {
                try {
                    if ($null -ne $Sync.WorkerHandle) {
                        $null = $Sync.WorkerPs.EndInvoke($Sync.WorkerHandle)
                    }
                } catch { }
                try { $Sync.WorkerPs.Dispose() } catch { }
                $Sync.WorkerPs = $null
                $Sync.WorkerHandle = $null
            }
        }
        #endregion

        #region UI Dispatcher Timer (Drains Queue Safely on UI Thread at 20Hz)
        $UiTimer = New-Object System.Windows.Threading.DispatcherTimer
        $UiTimer.Interval = [TimeSpan]::FromMilliseconds(50)
        $UiTimer.Add_Tick({
            if ($script:IsRunning) {
                $el = $script:Stopwatch.Elapsed
                $Controls["ElapsedText"].Text = "{0:00}:{1:00}" -f [int]$el.TotalMinutes, $el.Seconds
            }

            if ($script:CopiedResetAt -ne [DateTime]::MinValue -and [DateTime]::UtcNow -ge $script:CopiedResetAt) {
                $script:CopiedResetAt = [DateTime]::MinValue
                $Controls["CopyLogLabel"].Text = "Copy"
            }

            $msg = $null
            $processed = 0
            while ($processed -lt 60 -and $Sync.UiQueue.TryDequeue([ref]$msg)) {
                $processed++
                switch ($msg.Type) {
                    "Command" {
                        $Controls["ActiveCommandText"].Text = $msg.Text
                    }
                    "StepHeader" {
                        $Controls["OverallStepLabel"].Text = "Step $($msg.Step) of 3"
                        Set-HeroState -State "Running" -Title $msg.HeroTitle -Subtitle $msg.HeroSub
                    }
                    "Step" {
                        Set-StepCardState -Step $msg.Step -State $msg.State -BadgeText $msg.Badge -SubText $msg.Sub
                    }
                    "Progress" {
                        Set-LiveProgress -Step $msg.Step -Percent $msg.Percent -IsIndeterminate $msg.Indeterminate
                    }
                    "Log" {
                        Add-LogMessage $msg.Text
                    }
                    "Completed" {
                        $script:IsRunning = $false
                        $script:Stopwatch.Stop()
                        Cleanup-Worker

                        $Controls["MainProgressBar"].IsIndeterminate = $false
                        $Controls["MainProgressBar"].Value = 100
                        $Controls["HeroPercentText"].Text = "100%"
                        $Controls["ActiveCommandText"].Text = "Finished in $($Controls['ElapsedText'].Text) | SFC: $($msg.SfcSummary)"

                        if ($msg.HasWarnings) {
                            Set-HeroState -State "Warning" -Title "Maintenance Completed with Warnings" -Subtitle "SFC: $($msg.SfcSummary). Review the live command output below for details."
                        } else {
                            Set-HeroState -State "Success" -Title "System Maintenance Complete" -Subtitle "All stages completed cleanly - SFC: $($msg.SfcSummary)."
                        }

                        if ($msg.NeedsRestart) {
                            $Controls["FooterNoticeBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "WarningBgBrush")
                            $Controls["FooterNoticeIcon"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "WarningBrush")
                            $Controls["FooterNoticeText"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "WarningBrush")
                            $Controls["FooterNoticeIcon"].Text = [string][char]0xE7BA
                            $Controls["FooterNoticeText"].Text = "Repairs were applied - please restart your PC."
                            $Controls["FooterNoticeBadge"].Visibility = "Visible"
                            $Controls["RestartPcButton"].Visibility = "Visible"
                        } else {
                            $Controls["FooterNoticeBadge"].SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, "SuccessBgBrush")
                            $Controls["FooterNoticeIcon"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "SuccessBrush")
                            $Controls["FooterNoticeText"].SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, "SuccessBrush")
                            $Controls["FooterNoticeIcon"].Text = [string][char]0xE73E
                            $Controls["FooterNoticeText"].Text = "System healthy - no restart required."
                            $Controls["FooterNoticeBadge"].Visibility = "Visible"
                        }

                        $Controls["CancelButton"].Visibility = "Collapsed"
                        $Controls["StartButton"].Visibility = "Visible"
                        $Controls["StartButton"].IsEnabled = $true
                        $Controls["StartButtonIcon"].Text = [string][char]0xE72C
                        $Controls["StartButtonText"].Text = "Run Again"
                        $Controls["CloseButton"].IsEnabled = $true
                    }
                    "Cancelled" {
                        $script:IsRunning = $false
                        $script:Stopwatch.Stop()
                        Cleanup-Worker

                        for ($i = 1; $i -le 3; $i++) {
                            if ($script:StepStates[$i] -eq "Running") {
                                Set-StepCardState -Step $i -State "Cancelled" -BadgeText "Cancelled" -SubText "Cancelled by user"
                            }
                        }

                        $Controls["MainProgressBar"].IsIndeterminate = $false
                        $Controls["MainProgressBar"].Value = 0
                        $Controls["HeroPercentText"].Text = "0%"
                        $Controls["ActiveCommandText"].Text = "Operation cancelled by user"
                        Set-HeroState -State "Cancelled" -Title "Maintenance Cancelled" -Subtitle "The active operation was stopped. You can run maintenance again anytime."

                        $Controls["CancelButton"].Visibility = "Collapsed"
                        $Controls["StartButton"].Visibility = "Visible"
                        $Controls["StartButton"].IsEnabled = $true
                        $Controls["StartButtonIcon"].Text = [string][char]0xE768
                        $Controls["StartButtonText"].Text = "Start Maintenance"
                        $Controls["CloseButton"].IsEnabled = $true
                    }
                    "Failed" {
                        $script:IsRunning = $false
                        $script:Stopwatch.Stop()
                        Cleanup-Worker

                        $Controls["MainProgressBar"].IsIndeterminate = $false
                        $Controls["ActiveCommandText"].Text = "Error: $($msg.ErrorMessage)"
                        Set-HeroState -State "Error" -Title "Maintenance Failed" -Subtitle $msg.ErrorMessage

                        $Controls["CancelButton"].Visibility = "Collapsed"
                        $Controls["StartButton"].Visibility = "Visible"
                        $Controls["StartButton"].IsEnabled = $true
                        $Controls["CloseButton"].IsEnabled = $true
                    }
                }
            }

            if ($script:LogFlushNeeded) {
                $script:LogFlushNeeded = $false
                $Controls["LogTextBox"].Text = ($script:LogLines -join "`r`n")
                $Controls["LogTextBox"].ScrollToEnd()
                $Controls["LogCountText"].Text = "$($script:LogLines.Count) lines"
            }
        })
        #endregion

        #region Event Wiring & Lifecycle
        $Controls["ThemeAutoRadio"].Add_Checked({  $script:ThemePreference = "Auto";  Apply-Theme })
        $Controls["ThemeLightRadio"].Add_Checked({ $script:ThemePreference = "Light"; Apply-Theme })
        $Controls["ThemeDarkRadio"].Add_Checked({  $script:ThemePreference = "Dark";  Apply-Theme })

        $Controls["MinButton"].Add_Click({ $Window.WindowState = [System.Windows.WindowState]::Minimized })
        $Controls["MaxButton"].Add_Click({
            if ($Window.WindowState -eq [System.Windows.WindowState]::Maximized) {
                $Window.WindowState = [System.Windows.WindowState]::Normal
                $Controls["MaxButton"].Content = [string][char]0xE922
            } else {
                $Window.WindowState = [System.Windows.WindowState]::Maximized
                $Controls["MaxButton"].Content = [string][char]0xE923
            }
        })
        $Window.Add_StateChanged({
            if ($Window.WindowState -eq [System.Windows.WindowState]::Maximized) {
                $Controls["MaxButton"].Content = [string][char]0xE923
                $Controls["RootSurface"].Margin = New-Object System.Windows.Thickness(7)
            } else {
                $Controls["MaxButton"].Content = [string][char]0xE922
                $Controls["RootSurface"].Margin = New-Object System.Windows.Thickness(0)
            }
        })

        $Window.Add_SourceInitialized({
            Initialize-WindowBackdrop
            Apply-Theme
        })

        $Window.Add_Loaded({
            $UiTimer.Start()
            if ($AutoStartFlag) {
                Start-MaintenanceRun
            }
        })

        $CloseWindowAction = {
            if ($script:IsRunning) {
                $res = [System.Windows.MessageBox]::Show(
                    "Maintenance is currently running. Closing now will cancel the active DISM/SFC process. Continue?",
                    "Cancel Maintenance?",
                    [System.Windows.MessageBoxButton]::YesNo,
                    [System.Windows.MessageBoxImage]::Warning
                )
                if ($res -ne [System.Windows.MessageBoxResult]::Yes) {
                    return
                }
                $Sync.Runner.RequestCancel()
            }
            $UiTimer.Stop()
            Cleanup-Worker
            $Window.Close()
        }

        $Controls["CloseCaptionButton"].Add_Click($CloseWindowAction)
        $Controls["CloseButton"].Add_Click($CloseWindowAction)

        $Window.Add_Closing({
            param($s, $e)
            if ($script:IsRunning) {
                $Sync.Runner.RequestCancel()
            }
            $UiTimer.Stop()
            Cleanup-Worker
        })

        $Controls["StartButton"].Add_Click({ Start-MaintenanceRun })

        $Controls["CancelButton"].Add_Click({
            $Controls["CancelButton"].IsEnabled = $false
            $Controls["ActiveCommandText"].Text = "Stopping active process..."
            $Sync.Runner.RequestCancel()
        })

        $Controls["CopyLogButton"].Add_Click({
            try {
                $text = if ($script:LogLines.Count -gt 0) { $script:LogLines -join "`r`n" } else { "No output recorded yet." }
                [System.Windows.Clipboard]::SetText($text)
                $Controls["CopyLogLabel"].Text = "Copied!"
                $script:CopiedResetAt = [DateTime]::UtcNow.AddSeconds(2)
            } catch { }
        })

        $Controls["SaveLogButton"].Add_Click({
            $dlg = New-Object Microsoft.Win32.SaveFileDialog
            $dlg.Filter = "Log files (*.log;*.txt)|*.log;*.txt|All files (*.*)|*.*"
            $dlg.FileName = "WinSxS-Maintenance-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
            if ($dlg.ShowDialog() -eq $true) {
                ($script:LogLines -join "`r`n") | Set-Content -Path $dlg.FileName -Encoding UTF8
            }
        })

        $Controls["RestartPcButton"].Add_Click({
            $res = [System.Windows.MessageBox]::Show(
                "Restart your computer now to finish applying system repairs?",
                "Restart Computer",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question
            )
            if ($res -eq [System.Windows.MessageBoxResult]::Yes) {
                Restart-Computer -Force
            }
        })
        #endregion

        $null = $Window.ShowDialog()
    }
    catch {
        $errMsg = "Startup Error:`r`n$($_.Exception.Message)`r`n`r`n$($_.ScriptStackTrace)"
        try {
            $errMsg | Set-Content -Path (Join-Path $env:TEMP "WinSxS-Maintenance-Error.log") -Encoding UTF8
        } catch { }
        try {
            Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
            [System.Windows.MessageBox]::Show($errMsg, "Component Store Maintenance - Error", [System.Windows.MessageBoxButton]::OK, [System.Windows.MessageBoxImage]::Error) | Out-Null
        } catch {
            Write-Error $errMsg
        }
    }
}

# Run on STA thread if current PowerShell host is MTA
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -eq [System.Threading.ApartmentState]::STA) {
    & $MainUiScript $script:AutoStartRequested
} else {
    $staThread = New-Object System.Threading.Thread([System.Threading.ParameterizedThreadStart]{
        param($arg)
        & $arg.Script $arg.AutoStart
    })
    $staThread.SetApartmentState([System.Threading.ApartmentState]::STA)
    $staThread.Start(@{ Script = $MainUiScript; AutoStart = $script:AutoStartRequested })
    $staThread.Join()
}
#endregion


# SIG # Begin signature block
# MII9GQYJKoZIhvcNAQcCoII9CjCCPQYCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCA0C9r5b/FsRJW/
# D5St9zdF6W5TeoB0z6BIGT+Qh8UV+6CCId4wggXMMIIDtKADAgECAhBUmNLR1FsZ
# lUgTecgRwIeZMA0GCSqGSIb3DQEBDAUAMHcxCzAJBgNVBAYTAlVTMR4wHAYDVQQK
# ExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jvc29mdCBJZGVu
# dGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRob3JpdHkgMjAy
# MDAeFw0yMDA0MTYxODM2MTZaFw00NTA0MTYxODQ0NDBaMHcxCzAJBgNVBAYTAlVT
# MR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jv
# c29mdCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRo
# b3JpdHkgMjAyMDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALORKgeD
# Bmf9np3gx8C3pOZCBH8Ppttf+9Va10Wg+3cL8IDzpm1aTXlT2KCGhFdFIMeiVPvH
# or+Kx24186IVxC9O40qFlkkN/76Z2BT2vCcH7kKbK/ULkgbk/WkTZaiRcvKYhOuD
# PQ7k13ESSCHLDe32R0m3m/nJxxe2hE//uKya13NnSYXjhr03QNAlhtTetcJtYmrV
# qXi8LW9J+eVsFBT9FMfTZRY33stuvF4pjf1imxUs1gXmuYkyM6Nix9fWUmcIxC70
# ViueC4fM7Ke0pqrrBc0ZV6U6CwQnHJFnni1iLS8evtrAIMsEGcoz+4m+mOJyoHI1
# vnnhnINv5G0Xb5DzPQCGdTiO0OBJmrvb0/gwytVXiGhNctO/bX9x2P29Da6SZEi3
# W295JrXNm5UhhNHvDzI9e1eM80UHTHzgXhgONXaLbZ7LNnSrBfjgc10yVpRnlyUK
# xjU9lJfnwUSLgP3B+PR0GeUw9gb7IVc+BhyLaxWGJ0l7gpPKWeh1R+g/OPTHU3mg
# trTiXFHvvV84wRPmeAyVWi7FQFkozA8kwOy6CXcjmTimthzax7ogttc32H83rwjj
# O3HbbnMbfZlysOSGM1l0tRYAe1BtxoYT2v3EOYI9JACaYNq6lMAFUSw0rFCZE4e7
# swWAsk0wAly4JoNdtGNz764jlU9gKL431VulAgMBAAGjVDBSMA4GA1UdDwEB/wQE
# AwIBhjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBTIftJqhSobyhmYBAcnz1AQ
# T2ioojAQBgkrBgEEAYI3FQEEAwIBADANBgkqhkiG9w0BAQwFAAOCAgEAr2rd5hnn
# LZRDGU7L6VCVZKUDkQKL4jaAOxWiUsIWGbZqWl10QzD0m/9gdAmxIR6QFm3FJI9c
# Zohj9E/MffISTEAQiwGf2qnIrvKVG8+dBetJPnSgaFvlVixlHIJ+U9pW2UYXeZJF
# xBA2CFIpF8svpvJ+1Gkkih6PsHMNzBxKq7Kq7aeRYwFkIqgyuH4yKLNncy2RtNwx
# AQv3Rwqm8ddK7VZgxCwIo3tAsLx0J1KH1r6I3TeKiW5niB31yV2g/rarOoDXGpc8
# FzYiQR6sTdWD5jw4vU8w6VSp07YEwzJ2YbuwGMUrGLPAgNW3lbBeUU0i/OxYqujY
# lLSlLu2S3ucYfCFX3VVj979tzR/SpncocMfiWzpbCNJbTsgAlrPhgzavhgplXHT2
# 6ux6anSg8Evu75SjrFDyh+3XOjCDyft9V77l4/hByuVkrrOj7FjshZrM77nq81YY
# uVxzmq/FdxeDWds3GhhyVKVB0rYjdaNDmuV3fJZ5t0GNv+zcgKCf0Xd1WF81E+Al
# GmcLfc4l+gcK5GEh2NQc5QfGNpn0ltDGFf5Ozdeui53bFv0ExpK91IjmqaOqu/dk
# ODtfzAzQNb50GQOmxapMomE2gj4d8yu8l13bS3g7LfU772Aj6PXsCyM2la+YZr9T
# 03u4aUoqlmZpxJTG9F9urJh4iIAGXKKy7aIwggacMIIEhKADAgECAhMzAA5QoBzA
# 6RqoUzgTAAAADlCgMA0GCSqGSIb3DQEBDAUAMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBFT0MgQ0EgMDMwHhcNMjYxMjIzMDA0NTU1WhcNMjYxMjI2
# MDA0NTU1WjBdMQswCQYDVQQGEwJVUzELMAkGA1UECBMCcGExETAPBgNVBAcTCEFu
# bnZpbGxlMRYwFAYDVQQKEw1EYW5ueSBXYXJlaGFtMRYwFAYDVQQDEw1EYW5ueSBX
# YXJlaGFtMIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAiTAUMp6jgfJZ
# t2Obo1DtszAzjKqmTTOAUBiJdsKbK7j9/Ke3Li4xUsdYWAvYZJqHvZvd70caa1pY
# Fnk/4t4mVFeEhLrFSkLA3y9t/tiwFHsvaChOSsIEKo/u888ELANwjYVb24NMh2n5
# NR+zqrz3z91axyZiB0MBnRhM+Q2LegC9mzVTmyhKOMbQQTkObM/0sLxqeK+668xz
# H7FCepttVPUIBVYlo1G9EXzz0LeX9u0PhJLwQsLcshjBzP+Lw8+0jhvCCJAHXLnL
# Of21IGsDIqtgxLf0Nhj++QFGRcj601PbXzUhFINxS8GaUjxPZc7Nd0wwmVu6voe5
# Q9KotGxQkz3Amg93bL4qDwDfGQFF60z8ZuxXrLaC4t9D/OkCppisVSAAFgQfpR2N
# KfHzVzHHTwN7dqhyDACcsMIB67DBFq3q4ymAXBD75yF5bhGmZWZVVXuraRUrVJxU
# uq2mDExwiedKbVQysvoDVLlo3xLr/+3qYDNJertIjGZEaqX1YGe1AgMBAAGjggHW
# MIIB0jAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDA9BgNVHSUENjA0Bgor
# BgEEAYI3YQEABggrBgEFBQcDAwYcKwYBBAGCN2GCzMacVYPZpoJ1g5y2qSaCwfeU
# ZjAdBgNVHQ4EFgQU2wDWOZDbuEbBZaIuOqdy9w88onUwHwYDVR0jBBgwFoAUa16l
# NMMFxWJKIVqOq3NgYtSsY4UwZwYDVR0fBGAwXjBcoFqgWIZWaHR0cDovL3d3dy5t
# aWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSUQlMjBWZXJpZmll
# ZCUyMENTJTIwRU9DJTIwQ0ElMjAwMy5jcmwwdAYIKwYBBQUHAQEEaDBmMGQGCCsG
# AQUFBzAChlhodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01p
# Y3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEVPQyUyMENBJTIwMDMuY3J0
# MFQGA1UdIARNMEswSQYEVR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1p
# Y3Jvc29mdC5jb20vcGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wDQYJKoZIhvcN
# AQEMBQADggIBAC1kWY+lIQpI/hIsKkaJzsOqKLeXlASV3k0M48MwgzmSh5/vGU09
# RYMtqQI+t2mmcJr9166c4MOUD8IwHIxSGh+lvsT4K+eap81ExdG+Y/z/y2N33aAO
# C3s1rI2rSydMBjwDjF92uG/bDB1gYfXgQxWKosjfH14on3shIHZ14hB7+7+1+xTS
# Jevda7AmaVDpzwSyn9oeBw0wWj+7TibguPG2Ug5Zoy15/H2x3v3lIiuIz0SpFUaR
# YLKSID1ywn7FlPUP7rUrjoJkn3SI3RvBieZRgvgYIW29dSeWCOiDhiYyef35NSrU
# J28o15bfSXYDMd1stp3z2CjbfsuoJ4YyZTqd/Se/sazINYlIncVsj81uRgrpAMn8
# joNmPAXlPC+fV57wMLanoqssN+V8JMUougxZ4O2yqfsjBBwXF1IULm4Eg4B2V8DU
# WSrKlnVdHMHZFPgbFEo/7372AqjfU37/L0uvEZThEPbe5m1d/Hnz2C1g5oLf8pUx
# cpyMd57cN4v5XcyMQDxtbujlVr2lCXm2CUFydhWJjBsnK8dHtOy9zS+oL+66UKZt
# 8mvTafxOwrQ605P1C3jmkoqUbqFWOgb/ooUAP22nDnD1us9z6F/GWrNKQk/D/D5+
# fznpMk10LnIN076UhamQdPL8eLKtOwoFL5bboMuTGCU2nxkpMvNM3hR6MIIGnDCC
# BISgAwIBAgITMwAOUKAcwOkaqFM4EwAAAA5QoDANBgkqhkiG9w0BAQwFADBaMQsw
# CQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSswKQYD
# VQQDEyJNaWNyb3NvZnQgSUQgVmVyaWZpZWQgQ1MgRU9DIENBIDAzMB4XDTI2MTIy
# MzAwNDU1NVoXDTI2MTIyNjAwNDU1NVowXTELMAkGA1UEBhMCVVMxCzAJBgNVBAgT
# AnBhMREwDwYDVQQHEwhBbm52aWxsZTEWMBQGA1UEChMNRGFubnkgV2FyZWhhbTEW
# MBQGA1UEAxMNRGFubnkgV2FyZWhhbTCCAaIwDQYJKoZIhvcNAQEBBQADggGPADCC
# AYoCggGBAIkwFDKeo4HyWbdjm6NQ7bMwM4yqpk0zgFAYiXbCmyu4/fynty4uMVLH
# WFgL2GSah72b3e9HGmtaWBZ5P+LeJlRXhIS6xUpCwN8vbf7YsBR7L2goTkrCBCqP
# 7vPPBCwDcI2FW9uDTIdp+TUfs6q898/dWscmYgdDAZ0YTPkNi3oAvZs1U5soSjjG
# 0EE5DmzP9LC8anivuuvMcx+xQnqbbVT1CAVWJaNRvRF889C3l/btD4SS8ELC3LIY
# wcz/i8PPtI4bwgiQB1y5yzn9tSBrAyKrYMS39DYY/vkBRkXI+tNT2181IRSDcUvB
# mlI8T2XOzXdMMJlbur6HuUPSqLRsUJM9wJoPd2y+Kg8A3xkBRetM/GbsV6y2guLf
# Q/zpAqaYrFUgABYEH6UdjSnx81cxx08De3aocgwAnLDCAeuwwRat6uMpgFwQ++ch
# eW4RpmVmVVV7q2kVK1ScVLqtpgxMcInnSm1UMrL6A1S5aN8S6//t6mAzSXq7SIxm
# RGql9WBntQIDAQABo4IB1jCCAdIwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMC
# B4AwPQYDVR0lBDYwNAYKKwYBBAGCN2EBAAYIKwYBBQUHAwMGHCsGAQQBgjdhgszG
# nFWD2aaCdYOctqkmgsH3lGYwHQYDVR0OBBYEFNsA1jmQ27hGwWWiLjqncvcPPKJ1
# MB8GA1UdIwQYMBaAFGtepTTDBcViSiFajqtzYGLUrGOFMGcGA1UdHwRgMF4wXKBa
# oFiGVmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01pY3Jvc29m
# dCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEVPQyUyMENBJTIwMDMuY3JsMHQGCCsG
# AQUFBwEBBGgwZjBkBggrBgEFBQcwAoZYaHR0cDovL3d3dy5taWNyb3NvZnQuY29t
# L3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVkJTIwQ1MlMjBF
# T0MlMjBDQSUyMDAzLmNydDBUBgNVHSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcC
# ARYzaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRv
# cnkuaHRtMA0GCSqGSIb3DQEBDAUAA4ICAQAtZFmPpSEKSP4SLCpGic7Dqii3l5QE
# ld5NDOPDMIM5koef7xlNPUWDLakCPrdppnCa/deunODDlA/CMByMUhofpb7E+Cvn
# mqfNRMXRvmP8/8tjd92gDgt7NayNq0snTAY8A4xfdrhv2wwdYGH14EMViqLI3x9e
# KJ97ISB2deIQe/u/tfsU0iXr3WuwJmlQ6c8Esp/aHgcNMFo/u04m4LjxtlIOWaMt
# efx9sd795SIriM9EqRVGkWCykiA9csJ+xZT1D+61K46CZJ90iN0bwYnmUYL4GCFt
# vXUnlgjog4YmMnn9+TUq1CdvKNeW30l2AzHdbLad89go237LqCeGMmU6nf0nv7Gs
# yDWJSJ3FbI/NbkYK6QDJ/I6DZjwF5Twvn1ee8DC2p6KrLDflfCTFKLoMWeDtsqn7
# IwQcFxdSFC5uBIOAdlfA1FkqypZ1XRzB2RT4GxRKP+9+9gKo31N+/y9LrxGU4RD2
# 3uZtXfx589gtYOaC3/KVMXKcjHee3DeL+V3MjEA8bW7o5Va9pQl5tglBcnYViYwb
# JyvHR7Tsvc0vqC/uulCmbfJr02n8TsK0OtOT9Qt45pKKlG6hVjoG/6KFAD9tpw5w
# 9brPc+hfxlqzSkJPw/w+fn856TJNdC5yDdO+lIWpkHTy/HiyrTsKBS+W26DLkxgl
# Np8ZKTLzTN4UejCCBygwggUQoAMCAQICEzMAAAAVBT5uGY6TKdkAAAAAABUwDQYJ
# KoZIhvcNAQEMBQAwYzELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFU1pY3Jvc29mdCBD
# b3Jwb3JhdGlvbjE0MDIGA1UEAxMrTWljcm9zb2Z0IElEIFZlcmlmaWVkIENvZGUg
# U2lnbmluZyBQQ0EgMjAyMTAeFw0yNjAzMjYxODExMjhaFw0zMTAzMjYxODExMjha
# MFoxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# KzApBgNVBAMTIk1pY3Jvc29mdCBJRCBWZXJpZmllZCBDUyBFT0MgQ0EgMDMwggIi
# MA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDg9Ms9AqovDnMePvMOe+KybhCd
# 8+lokzYORlS3kBVXseecbyGwBcsenlm5bLtMGPjiIFLzBQF+ghlVV/U29q5GcdeE
# EBCHTTGhL2koIrLc4UrliMRcbv9mOMtR/l7/xAmv0Fx4BJHn1dHt37fvrBqXmKjK
# fGf5DpyO/+hnV7TEreMtS19iO+bjZ/9Hnpg3PCk0e7YSbRTFkx97FZwRWpC4s3Ne
# pRfRXQh/WMAj7JmsYeVZohi4TF5yW2JMrJZqwHcyzJZYtD2Hlno5ZEJkdiZcEaxH
# OobmwO06Z1J9c23ps9PGIhGaq1sKLEAz9Doc5rLkYWGteDrscKhAp2kIc/oYlH9I
# j6BkOqqgWINEkEtC8ZNG1Mak+h3o65aj0iQKmdxW7IZaHO5cuyoMi+KtYfXeIIg3
# sVIbS2EL8kUtsDGdEqNqAq/isqTi1jXqLe6iKp1ni1SPdvPW9G03CTsYF68b/yuI
# QRwbdoBCXemMNJCS0dorCRY4b2WAAy4ng7SANcEgrBgZf535+QfLU5hGzrKjIpbM
# abauWb5FKWUKkMsPcXFkXRWO4noKPm4KWlFypqOpbJ/KONVReIlxHQRegAOBzIhR
# B7gr9IDQ1sc2MgOgQ+xVGW4oq4HD0mfAiwiyLskZrkaQ7JoanYjBNcR9RS26YxAV
# bcBtLitFTzCIEg5ZdQIDAQABo4IB3DCCAdgwDgYDVR0PAQH/BAQDAgGGMBAGCSsG
# AQQBgjcVAQQDAgEAMB0GA1UdDgQWBBRrXqU0wwXFYkohWo6rc2Bi1KxjhTBUBgNV
# HSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcCARYzaHR0cDovL3d3dy5taWNyb3Nv
# ZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnkuaHRtMBkGCSsGAQQBgjcUAgQM
# HgoAUwB1AGIAQwBBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgwFoAU2UEp
# sA8PY2zvadf1zSmepEhqMOYwcAYDVR0fBGkwZzBloGOgYYZfaHR0cDovL3d3dy5t
# aWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSUQlMjBWZXJpZmll
# ZCUyMENvZGUlMjBTaWduaW5nJTIwUENBJTIwMjAyMS5jcmwwfQYIKwYBBQUHAQEE
# cTBvMG0GCCsGAQUFBzAChmFodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3Bz
# L2NlcnRzL01pY3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDb2RlJTIwU2lnbmlu
# ZyUyMFBDQSUyMDIwMjEuY3J0MA0GCSqGSIb3DQEBDAUAA4ICAQBdbiI8zwXLX8gl
# JEh/8Q22UMCUhWBO46Z9FPhwOR3mdlqRVLkYOon/MczUwrjDhx3X99SPH5PSflkG
# oTvnO9ZWHM5YFVYpO7NYuB+mfVSGAGZwiGOASWk0i2B7vn9nElJJmoiXxugfH5Yd
# BsrUgTt0AFNXkzmqTgk+S1Hxb1u/0HCqEHVZPk2A/6eJXYbtpRM5Fcz00jisUl9B
# RZgSebODV85bBzOveqyC3f0PnHCxRJNhMb8xP/sB/VI7pf2rheSV7zqUSv8vn/fI
# MblXeaVIlpqoq8SP9BJMjE/CoVXJxnkZQRM1Fa7kN9yztvReOhxSgPgpZx/Xl/jk
# wyEFVJTBfBp3sTgfIc/pmqv2ehtakL2AEj78EmOPQohxJT3wyX+P78GA25tLpAvz
# j3RMMHd8z18ZuuVi+60MAzGpOASH1L8Nlr3fZRZnQO+pyye2DCvYmHaIfdUgYJqn
# 7noxxGVv89+RaETh1tgCDvwNpFCSG7vl5A4ako+2fx409r9TWjXC7Oif1IQ5ZJzB
# 4Rf8GvBiHYjvMmHpledp1FGRLdSRFVpC3/OKpZY6avIqZp7+8pP/WQP903DdgrvA
# T6W4xPOBxXPa4tGksN3SuqJaiFYHSNyeBufn8iseujW4IbBSbHD4BPqbF3qZ+7nG
# 9d/d/G2/Lx4kH9cCmBfmsZdSkHmukDCCB54wggWGoAMCAQICEzMAAAAHh6M0o3ul
# jhwAAAAAAAcwDQYJKoZIhvcNAQEMBQAwdzELMAkGA1UEBhMCVVMxHjAcBgNVBAoT
# FU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjFIMEYGA1UEAxM/TWljcm9zb2Z0IElkZW50
# aXR5IFZlcmlmaWNhdGlvbiBSb290IENlcnRpZmljYXRlIEF1dGhvcml0eSAyMDIw
# MB4XDTIxMDQwMTIwMDUyMFoXDTM2MDQwMTIwMTUyMFowYzELMAkGA1UEBhMCVVMx
# HjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjE0MDIGA1UEAxMrTWljcm9z
# b2Z0IElEIFZlcmlmaWVkIENvZGUgU2lnbmluZyBQQ0EgMjAyMTCCAiIwDQYJKoZI
# hvcNAQEBBQADggIPADCCAgoCggIBALLwwK8ZiCji3VR6TElsaQhVCbRS/3pK+MHr
# JSj3Zxd3KU3rlfL3qrZilYKJNqztA9OQacr1AwoNcHbKBLbsQAhBnIB34zxf52bD
# pIO3NJlfIaTE/xrweLoQ71lzCHkD7A4As1Bs076Iu+mA6cQzsYYH/Cbl1icwQ6C6
# 5rU4V9NQhNUwgrx9rGQ//h890Q8JdjLLw0nV+ayQ2Fbkd242o9kH82RZsH3HEyqj
# AB5a8+Ae2nPIPc8sZU6ZE7iRrRZywRmrKDp5+TcmJX9MRff241UaOBs4NmHOyke8
# oU1TYrkxh+YeHgfWo5tTgkoSMoayqoDpHOLJs+qG8Tvh8SnifW2Jj3+ii11TS8/F
# GngEaNAWrbyfNrC69oKpRQXY9bGH6jn9NEJv9weFxhTwyvx9OJLXmRGbAUXN1U9n
# f4lXezky6Uh/cgjkVd6CGUAf0K+Jw+GE/5VpIVbcNr9rNE50Sbmy/4RTCEGvOq3G
# hjITbCa4crCzTTHgYYjHs1NbOc6brH+eKpWLtr+bGecy9CrwQyx7S/BfYJ+ozst7
# +yZtG2wR461uckFu0t+gCwLdN0A6cFtSRtR8bvxVFyWwTtgMMFRuBa3vmUOTnfKL
# sLefRaQcVTgRnzeLzdpt32cdYKp+dhr2ogc+qM6K4CBI5/j4VFyC4QFeUP2YAidL
# tvpXRRo3AgMBAAGjggI1MIICMTAOBgNVHQ8BAf8EBAMCAYYwEAYJKwYBBAGCNxUB
# BAMCAQAwHQYDVR0OBBYEFNlBKbAPD2Ns72nX9c0pnqRIajDmMFQGA1UdIARNMEsw
# SQYEVR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20v
# cGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wGQYJKwYBBAGCNxQCBAweCgBTAHUA
# YgBDAEEwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTIftJqhSobyhmYBAcn
# z1AQT2ioojCBhAYDVR0fBH0wezB5oHegdYZzaHR0cDovL3d3dy5taWNyb3NvZnQu
# Y29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJpZmljYXRp
# b24lMjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIwLmNybDCB
# wwYIKwYBBQUHAQEEgbYwgbMwgYEGCCsGAQUFBzAChnVodHRwOi8vd3d3Lm1pY3Jv
# c29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29mdCUyMElkZW50aXR5JTIwVmVy
# aWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRlJTIwQXV0aG9yaXR5JTIwMjAy
# MC5jcnQwLQYIKwYBBQUHMAGGIWh0dHA6Ly9vbmVvY3NwLm1pY3Jvc29mdC5jb20v
# b2NzcDANBgkqhkiG9w0BAQwFAAOCAgEAfyUqnv7Uq+rdZgrbVyNMul5skONbhls5
# fccPlmIbzi+OwVdPQ4H55v7VOInnmezQEeW4LqK0wja+fBznANbXLB0KrdMCbHQp
# bLvG6UA/Xv2pfpVIE1CRFfNF4XKO8XYEa3oW8oVH+KZHgIQRIwAbyFKQ9iyj4aOW
# eAzwk+f9E5StNp5T8FG7/VEURIVWArbAzPt9ThVN3w1fAZkF7+YU9kbq1bCR2YD+
# MtunSQ1Rft6XG7b4e0ejRA7mB2IoX5hNh3UEauY0byxNRG+fT2MCEhQl9g2i2fs6
# VOG19CNep7SquKaBjhWmirYyANb0RJSLWjinMLXNOAga10n8i9jqeprzSMU5ODmr
# MCJE12xS/NWShg/tuLjAsKP6SzYZ+1Ry358ZTFcx0FS/mx2vSoU8s8HRvy+rnXqy
# UJ9HBqS0DErVLjQwK8VtsBdekBmdTbQVoCgPCqr+PDPB3xajYnzevs7eidBsM71P
# INK2BoE2UfMwxCCX3mccFgx6UsQeRSdVVVNSyALQe6PT12418xon2iDGE81OGCre
# LzDcMAZnrUAx4XQLUz6ZTl65yPUiOh3k7Yww94lDf+8oG2oZmDh5O1Qe38E+M3vh
# KwmzIeoB1dVLlz4i3IpaDcR+iuGjH2TdaC1ZOmBXiCRKJLj4DT2uhJ04ji+tHD6n
# 58vhavFIrmcxghqRMIIajQIBATBxMFoxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVN
# aWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJRCBWZXJp
# ZmllZCBDUyBFT0MgQ0EgMDMCEzMADlCgHMDpGqhTOBMAAAAOUKAwDQYJYIZIAWUD
# BAIBBQCgXjAQBgorBgEEAYI3AgEMMQIwADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGC
# NwIBBDAvBgkqhkiG9w0BCQQxIgQg808Dgr2hemi9TAvLykbTBiZU/FrCMLNNbmLd
# oAao1V4wDQYJKoZIhvcNAQEBBQAEggGAAevYRsDsl/6h1x7PT6j2bRT3EjF4gd4u
# tBmLblzkmOhjMlKYhs/bCsgUrzG4ANPe18ar5sHkasxEhtGgb59q6nc/pzPvPAW4
# x8DZv50cTdICSvJ68F0E2OSYR7BzRp89f2FYs/7KiYEPwg9zWEIqUxpwqK0Wgh0P
# iarQ0v/mjoedcRvD1d8evEpD23btaR7YTciR5foUxWM0VTS/hGEQ4S5OxekOoCfw
# JHO+9zDOUsVeOo0KpafJNcmfiTLvJJ83cQfpslwHlv+8dCZjrdq9bcmoDDdjk1mZ
# yDU/JmQL8loI73HQXky0mb6NDRfwHheUoEArVoOttx70RttN85nlpbf8bSfF8MEP
# ytG8Jb3AD37+raVcn8Km6JujOW9sL4NMnShg3niE11BSpCEjjsIVwcxBvjMPbI/T
# pKCvtElRXs43HtA6yZaIJ78UlxM50ixjH7ISsHarkTal7E/COs1Uro7SvYrA4thw
# hf6DBk1yNgIXZVjiHdhcV+ikw/puesdaoYIYETCCGA0GCisGAQQBgjcDAwExghf9
# MIIX+QYJKoZIhvcNAQcCoIIX6jCCF+YCAQMxDzANBglghkgBZQMEAgEFADCCAWIG
# CyqGSIb3DQEJEAEEoIIBUQSCAU0wggFJAgEBBgorBgEEAYRZCgMBMDEwDQYJYIZI
# AWUDBAIBBQAEIA+oIf4FfBLj1bbvqwENakUyu4+eS7J78gOTjvspNVDoAgZrKo+i
# rSEYEzIwMjYxMjIzMDkwMTM5LjU2MlowBIACAfSggeGkgd4wgdsxCzAJBgNVBAYT
# AlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1pY3Jvc29mdCBB
# bWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo3QTAw
# LTA1RTAtRDk0NzE1MDMGA1UEAxMsTWljcm9zb2Z0IFB1YmxpYyBSU0EgVGltZSBT
# dGFtcGluZyBBdXRob3JpdHmggg8hMIIHgjCCBWqgAwIBAgITMwAAAAXlzw//Zi7J
# hwAAAAAABTANBgkqhkiG9w0BAQwFADB3MQswCQYDVQQGEwJVUzEeMBwGA1UEChMV
# TWljcm9zb2Z0IENvcnBvcmF0aW9uMUgwRgYDVQQDEz9NaWNyb3NvZnQgSWRlbnRp
# dHkgVmVyaWZpY2F0aW9uIFJvb3QgQ2VydGlmaWNhdGUgQXV0aG9yaXR5IDIwMjAw
# HhcNMjAxMTE5MjAzMjMxWhcNMzUxMTE5MjA0MjMxWjBhMQswCQYDVQQGEwJVUzEe
# MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3Nv
# ZnQgUHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDCCAiIwDQYJKoZIhvcN
# AQEBBQADggIPADCCAgoCggIBAJ5851Jj/eDFnwV9Y7UGIqMcHtfnlzPREwW9ZUZH
# d5HBXXBvf7KrQ5cMSqFSHGqg2/qJhYqOQxwuEQXG8kB41wsDJP5d0zmLYKAY8Zxv
# 3lYkuLDsfMuIEqvGYOPURAH+Ybl4SJEESnt0MbPEoKdNihwM5xGv0rGofJ1qOYST
# Ncc55EbBT7uq3wx3mXhtVmtcCEr5ZKTkKKE1CxZvNPWdGWJUPC6e4uRfWHIhZcgC
# sJ+sozf5EeH5KrlFnxpjKKTavwfFP6XaGZGWUG8TZaiTogRoAlqcevbiqioUz1Yt
# 4FRK53P6ovnUfANjIgM9JDdJ4e0qiDRm5sOTiEQtBLGd9Vhd1MadxoGcHrRCsS5r
# O9yhv2fjJHrmlQ0EIXmp4DhDBieKUGR+eZ4CNE3ctW4uvSDQVeSp9h1SaPV8UWEf
# yTxgGjOsRpeexIveR1MPTVf7gt8hY64XNPO6iyUGsEgt8c2PxF87E+CO7A28TpjN
# q5eLiiunhKbq0XbjkNoU5JhtYUrlmAbpxRjb9tSreDdtACpm3rkpxp7AQndnI0Sh
# u/fk1/rE3oWsDqMX3jjv40e8KN5YsJBnczyWB4JyeeFMW3JBfdeAKhzohFe8U5w9
# WuvcP1E8cIxLoKSDzCCBOu0hWdjzKNu8Y5SwB1lt5dQhABYyzR3dxEO/T1K/BVF3
# rV69AgMBAAGjggIbMIICFzAOBgNVHQ8BAf8EBAMCAYYwEAYJKwYBBAGCNxUBBAMC
# AQAwHQYDVR0OBBYEFGtpKDo1L0hjQM972K9J6T7ZPdshMFQGA1UdIARNMEswSQYE
# VR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtp
# b3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wEwYDVR0lBAwwCgYIKwYBBQUHAwgwGQYJ
# KwYBBAGCNxQCBAweCgBTAHUAYgBDAEEwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSME
# GDAWgBTIftJqhSobyhmYBAcnz1AQT2ioojCBhAYDVR0fBH0wezB5oHegdYZzaHR0
# cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSWRl
# bnRpdHklMjBWZXJpZmljYXRpb24lMjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRo
# b3JpdHklMjAyMDIwLmNybDCBlAYIKwYBBQUHAQEEgYcwgYQwgYEGCCsGAQUFBzAC
# hnVodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29m
# dCUyMElkZW50aXR5JTIwVmVyaWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRl
# JTIwQXV0aG9yaXR5JTIwMjAyMC5jcnQwDQYJKoZIhvcNAQEMBQADggIBAF+Idsd+
# bbVaFXXnTHho+k7h2ESZJRWluLE0Oa/pO+4ge/XEizXvhs0Y7+KVYyb4nHlugBes
# nFqBGEdC2IWmtKMyS1OWIviwpnK3aL5JedwzbeBF7POyg6IGG/XhhJ3UqWeWTO+C
# zb1c2NP5zyEh89F72u9UIw+IfvM9lzDmc2O2END7MPnrcjWdQnrLn1Ntday7JSyr
# DvBdmgbNnCKNZPmhzoa8PccOiQljjTW6GePe5sGFuRHzdFt8y+bN2neF7Zu8hTO1
# I64XNGqst8S+w+RUdie8fXC1jKu3m9KGIqF4aldrYBamyh3g4nJPj/LR2CBaLyD+
# 2BuGZCVmoNR/dSpRCxlot0i79dKOChmoONqbMI8m04uLaEHAv4qwKHQ1vBzbV/nG
# 89LDKbRSSvijmwJwxRxLLpMQ/u4xXxFfR4f/gksSkbJp7oqLwliDm/h+w0aJ/U5c
# cnYhYb7vPKNMN+SZDWycU5ODIRfyoGl59BsXR/HpRGtiJquOYGmvA/pk5vC1lcnb
# eMrcWD/26ozePQ/TWfNXKBOmkFpvPE8CH+EeGGWzqTCjdAsno2jzTeNSxlx3glDG
# Jgcdz5D/AAxw9Sdgq/+rY7jjgs7X6fqPTXPmaCAJKVHAP19oEjJIBwD1LyHbaEgB
# xFCogYSOiUIr0Xqcr1nJfiWG2GwYe6ZoAF1bMIIHlzCCBX+gAwIBAgITMwAAAF3G
# OXhPQH0z/QAAAAAAXTANBgkqhkiG9w0BAQwFADBhMQswCQYDVQQGEwJVUzEeMBwG
# A1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQg
# UHVibGljIFJTQSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDAeFw0yNjA5MTcxODU3MjFa
# Fw0yNzA5MTQxODU3MjFaMIHbMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGlu
# Z3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBv
# cmF0aW9uMSUwIwYDVQQLExxNaWNyb3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScw
# JQYDVQQLEx5uU2hpZWxkIFRTUyBFU046N0EwMC0wNUUwLUQ5NDcxNTAzBgNVBAMT
# LE1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWUgU3RhbXBpbmcgQXV0aG9yaXR5MIIC
# IjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAnfeo3PEUD4ms6oOxxnr50+xX
# sYIC89uEGj2MMjXhwsmk31IRN7u7diRWxUr1PfVqZUQSwpJ0NlB4Np5ImpQ2wio7
# MbAEu7GT9fw2VlGJBdanG87gNKKRr91ipU6R+HS2vsmGSAkX1uKg/LAuUttZ9HMk
# 4IZPt2jyP/UsUxNB8MEsDb+1jVODSksDGZytN2ImF85UbZ84sAGzkIwapHjVjLIO
# cI07nfunp/8psYD+l4G6TTV+QI9KyBKpHGg945xF5Bju8jo7auPPnHvMSj2hzGfn
# ZKw8FlPqmAepuXClZRvpvtqHPLze6bgMLRIy9R/SGyb/T7723i9CavF5VxM11REB
# vBcNQtX1QvZ3zWqMPpk9u4sKgnacVVrB6V2+z1gl5PiaEbQ6k/7sii90m7buyp1n
# hPxtVaup3up25vs0kAOaOJPOnzG4uZCsB0NH8+EENAWCDP6PzxLnVmbKJwdydCRW
# 0Q8qL+SyIdJXMrKx85c4MTNr0hmnjmatRWP8lMij6edIYWPLxIWx5dJOYn4aVEmF
# 5GeFAoZRKxzPQw1jfUQnEA7xJ0+olpHbPfQbxi8k2BOLSlQzHR5vAa2q4X+X7KPg
# XV/PRIOYJnUuKSqmk0Sy2LEkfBrfZ9v35qpv5QYFH8DWGvShGglZsBuJMIXVLIyT
# 1siEJ89fYmAsMM39jM0CAwEAAaOCAcswggHHMB0GA1UdDgQWBBRD2wpdmU7wfh5W
# 7f3lqGjIf1rnuTAfBgNVHSMEGDAWgBRraSg6NS9IY0DPe9ivSek+2T3bITBsBgNV
# HR8EZTBjMGGgX6BdhltodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2Ny
# bC9NaWNyb3NvZnQlMjBQdWJsaWMlMjBSU0ElMjBUaW1lc3RhbXBpbmclMjBDQSUy
# MDIwMjAuY3JsMHkGCCsGAQUFBwEBBG0wazBpBggrBgEFBQcwAoZdaHR0cDovL3d3
# dy5taWNyb3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBQdWJsaWMl
# MjBSU0ElMjBUaW1lc3RhbXBpbmclMjBDQSUyMDIwMjAuY3J0MAwGA1UdEwEB/wQC
# MAAwFgYDVR0lAQH/BAwwCgYIKwYBBQUHAwgwDgYDVR0PAQH/BAQDAgeAMGYGA1Ud
# IARfMF0wUQYMKwYBBAGCN0yDfQEBMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cu
# bWljcm9zb2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTAIBgZngQwB
# BAIwDQYJKoZIhvcNAQEMBQADggIBAELIRPApwy7XbiTh4WhtQ6gKfJeKC1/pHJUN
# X+CMvvdgV8Feg7o4paA4m/pCs0+vNxB/LSQLrSzjZgJrhpRaATTi2ih2jaUcn12K
# axfa+BjVHMysfIYjGY9GhIlaZR1m+sPaktieppf8rIz/lX8+Wx7ozgaFEYnU076R
# 6tCbF3VxO5/BybUrXHMIMocNtQZ7eQtHcwE2wgotoGzmz0uU2gJiL7nWvl4fatCU
# ctOWBCYOH90rTvdUON0+VtABpas/mhXurQypBVWbITPirdcHiEqAe2KcUHMCeazB
# sUvhHfIsQ0KxHeIPADpYJkVRNMxBCighDoitsHLQX74/4cIk8xKPo6CQ5eY1AUIu
# WY6DiXQ4FmjVOg+gIEMieDyOQiukmMTdMc6YK3kYH/XbyxkSUKzs6Gr8HkkBZiU3
# syLke3CadevKdo/hFXSPZuLWWvV5hjo3ad8x4Pg3oWouH9vP+wmrrDzVKa/pnHRY
# RkCic+lJKCMc+4IFc8w9g5SCkoU+n4nCxgwCO68qPyacs1OGxlVq34wfwwdCILMR
# 7ctM5voCfP6r7G67X4PUfXW5DJwo6ZHed1zroRj4jIaxZ5L9INnuS9cValdwr+NY
# Im5nk5sQAJzBp7u6UbvyGbtWXYPNtx2Jvv8RNYTTzPqaFaJ2YzmaYOts5AbDvyRH
# 2vNhyZNKMYIHQzCCBz8CAQEweDBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWlj
# cm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lc3RhbXBpbmcgQ0EgMjAyMAITMwAAAF3GOXhPQH0z/QAAAAAAXTANBglg
# hkgBZQMEAgEFAKCCBJwwEQYLKoZIhvcNAQkQAg8xAgUAMBoGCSqGSIb3DQEJAzEN
# BgsqhkiG9w0BCRABBDAcBgkqhkiG9w0BCQUxDxcNMjYxMjIzMDkwMTM5WjAvBgkq
# hkiG9w0BCQQxIgQgBd9vYCizQHCRzQuOTOPkK41zkVXgJtvj9TjBW2BF+0kwgbkG
# CyqGSIb3DQEJEAIvMYGpMIGmMIGjMIGgBCAtNWRLb+nz7kJioWWnRqK5hoUAQ15v
# 3MvrF73cxAJKXTB8MGWkYzBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWljcm9z
# b2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJTQSBU
# aW1lc3RhbXBpbmcgQ0EgMjAyMAITMwAAAF3GOXhPQH0z/QAAAAAAXTCCA14GCyqG
# SIb3DQEJEAISMYIDTTCCA0mhggNFMIIDQTCCAikCAQEwggEJoYHhpIHeMIHbMQsw
# CQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9u
# ZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSUwIwYDVQQLExxNaWNy
# b3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScwJQYDVQQLEx5uU2hpZWxkIFRTUyBF
# U046N0EwMC0wNUUwLUQ5NDcxNTAzBgNVBAMTLE1pY3Jvc29mdCBQdWJsaWMgUlNB
# IFRpbWUgU3RhbXBpbmcgQXV0aG9yaXR5oiMKAQEwBwYFKw4DAhoDFQC9p7q1tbGA
# zwdowGwPEcSazJaQ9aBnMGWkYzBhMQswCQYDVQQGEwJVUzEeMBwGA1UEChMVTWlj
# cm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUHVibGljIFJT
# QSBUaW1lc3RhbXBpbmcgQ0EgMjAyMDANBgkqhkiG9w0BAQsFAAIFAO7VtuMwIhgP
# MjAyNjEyMjMwMjU2MzVaGA8yMDI2MTIyNDAyNTYzNVowdDA6BgorBgEEAYRZCgQB
# MSwwKjAKAgUA7tW24wIBADAHAgEAAgIOHTAHAgEAAgISWTAKAgUA7tcIYwIBADA2
# BgorBgEEAYRZCgQCMSgwJjAMBgorBgEEAYRZCgMCoAowCAIBAAIDB6EgoQowCAIB
# AAIDAYagMA0GCSqGSIb3DQEBCwUAA4IBAQAOYz1gD3dKBkIPaGZQ7yPpF42ytwHz
# bu2HEchfPZK1O41XQbEGSpDUfL48nF+Z4ERN8WmDGRLTUXu6hkE+PQlmPiX5o/yD
# UBCaVoGTsMwWYfee5yF1rd/kGkmmGiziTqexgaWbIxb/iEncTJG/FQI8V/Ey4jcN
# BfgfEvpyDO5P85bd0YEF97XdeIisMDahQSt8/njG/RV5SE74hK4rWtkTFsB8GD0c
# eHHbiB4ODsCXIlP6IKvczPMtAIHAxYOofM7hsCxCwc6itbbagxwaMFW89BuHpKEL
# PRnl7qD6O+tJxkBuG1TFAmsYmOp3Wq7mhjNl95gaE3hCarbHRwXswL/ZMA0GCSqG
# SIb3DQEBAQUABIICADbNPI1xmpL5jQPHvxVthTZ1LzmmuR5duh5k74GnsZBnKlAj
# elLOn/e8sx2Pv1EFj2uhBS55T7ZmlG5R0u4flusC7fn+e5vF8LlOI6m59L2R6ZgR
# CylcFo+8KpNtdU5RSsssEoFcrg2TRcBMPxiK4E4LXNINEppaairVouKC1KEYHPuM
# xcR71xTbbyH6a/d/85Pqs1VrE58r81TnIbdoiZ9/Nif23NNUOpk0WqihDQDJH//d
# 74zBkUq3DCCj26cKNDz1+UAvNe/2Asi4VtpkFXoYcy67Sumq5ceR+d6+bSLk65b3
# Zju7E+pV2bm2h7UHqG7AdZvSASwGm5gFQ9tkIKcTRUXmKF96IypvslHuJ77/BCpb
# SLOtJjNU29R6XBAO1pGAF9COLgM4m2MeVca67PHxBHfluQ1PVu54wGdbeDmCE9ak
# Qg9neOiaYbw2JWDe3xUQNKU/j+rccQpWmpPGoG4z4r6JNKDJQwxmZEsRMIsV8Y55
# P25MwRzLygPmsbKN6jpmyjUjpO7DnLNmDtopSs/TzAqtAp6EBZWkvL7TJS1W7Lcs
# UGlH+tVm1vfqhIya5e3s5d8FTe/3nq2i69elFp2+44Xf7fCvGNGYziQvbzez0VLv
# MbUIuvjqJJmPKMUGQC0kyfZcYcnSKgldjPuBO8Kka06Kfe2dK6adWjZxFqBO
# SIG # End signature block

