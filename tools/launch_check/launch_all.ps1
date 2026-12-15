<#
.SYNOPSIS
  各プロファイルを bin\fitom_cli.exe で1本ずつ起動し、起動ログを集計する。

.DESCRIPTION
  config/profiles/*.profile.json を順に起動し、初期化が終わる (logs/fitom.log に
  FITOM initialized が出る) のを待って止め、logs/fitom.log を退避してから次へ進む。
  プロファイルごとに、HWPort・デバイス・エラー・警告の件数と、
  警告の種類ごとの件数(数字を N に置き換えてまとめたもの)を出す。

  分かるのはデバイスとバンクのロードまでで、音が意図どおり鳴るかは分からない。

  終了コード: Failed to create HWPort・unknown chip・[error]・[fatal] のどれかが出たか、
  ログが残らなかったか、初期化が終わらなかったプロファイルがあれば 1、それ以外は 0。

.PARAMETER Name
  起動するプロファイル名 (.profile.json を除いた部分)。省略時は全プロファイル。

.PARAMETER Seconds
  初期化が終わるのを待つ上限の秒数。デフォルト: 60

.PARAMETER OutDir
  プロファイルごとのログの退避先。デフォルト: logs\launch_check

.EXAMPLE
  .\tools\launch_check\launch_all.ps1
  .\tools\launch_check\launch_all.ps1 -Name emu_opm,emu_msx
#>
param(
    [string[]]$Name,
    [int]$Seconds = 60,
    [string]$OutDir
)

$ErrorActionPreference = "Stop"
$Stage = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if (-not $OutDir) { $OutDir = Join-Path $Stage "logs\launch_check" }
$Cli = Join-Path $Stage "bin\fitom_cli.exe"
$Log = Join-Path $Stage "logs\fitom.log"
$ConOut = Join-Path $env:TEMP "fitom_launch_all.stdout.txt"
$ConErr = Join-Path $env:TEMP "fitom_launch_all.stderr.txt"

if (-not (Test-Path $Cli)) { throw "$Cli がありません。setup.ps1 で配置してください" }
# 既に動いている fitom_cli がログを掴んでいると、ログが混ざる
if (Get-Process -Name fitom_cli -ErrorAction SilentlyContinue) {
    throw "fitom_cli が既に動いています。止めてから実行してください"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$profiles = Get-ChildItem (Join-Path $Stage "config\profiles\*.profile.json") | Sort-Object Name
if ($Name) {
    # powershell -File 経由では a,b が配列にならず1つの文字列で届く
    $Name = $Name -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    $profiles = $profiles | Where-Object { $Name -contains ($_.Name -replace '\.profile\.json$', '') }
    if (-not $profiles) { throw "該当するプロファイルがありません: $($Name -join ', ')" }
}

$counters = [ordered]@{
    'HWPort opened'           = 'HWPort opened'
    'Device added'            = 'Device added'
    'Failed to create HWPort' = 'Failed to create HWPort'
    'unknown chip'            = 'unknown chip'
    'error'                   = '\[(error|fatal)\]'
    'warning'                 = '\[warning\]'
}
$fatal = 'Failed to create HWPort', 'unknown chip', 'error'
$InitMarker = 'FITOM initialized'

# fitom_cli が書いている最中のログを、書き込みを妨げずに読む
function Test-LogContains($path, $text) {
    if (-not (Test-Path $path)) { return $false }
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { return (New-Object IO.StreamReader($fs)).ReadToEnd().Contains($text) } finally { $fs.Dispose() }
    } catch [IO.IOException] { return $false }
}

# fitom_cli は SIGINT で終了しないため、強制終了して WaitForExit で確実に止める
Push-Location $Stage
$failed = $false
try {
    foreach ($p in $profiles) {
        $profileName = $p.Name -replace '\.profile\.json$', ''
        if (Test-Path $Log) { Remove-Item $Log -Force }
        # fitom_cli はログと同じ内容をコンソールにも出す。隠した窓のコンソールへ出すと初期化に
        # 数十秒かかることがあり、ファイルへ向けると多くは 2 秒ほどで終わる
        $proc = Start-Process -FilePath $Cli -ArgumentList "config\profiles\$($p.Name)" -PassThru -NoNewWindow `
            -RedirectStandardOutput $ConOut -RedirectStandardError $ConErr
        # 初期化にかかる時間は一定しない。決めた秒数で止めると、バンクの読み込みの途中で
        # 切れたログを数え、後に出る警告を取りこぼす
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $initDone = $false
        while (-not $proc.HasExited -and $sw.Elapsed.TotalSeconds -lt $Seconds) {
            if (Test-LogContains $Log $InitMarker) { $initDone = $true; break }
            Start-Sleep -Milliseconds 250
        }
        $initDoneAt = $sw.Elapsed.TotalSeconds
        # 初期化の後に MIDI 入力を開く行が続く
        if ($initDone) { Start-Sleep -Seconds 2 }
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
        $proc.WaitForExit()

        $dst = Join-Path $OutDir "$profileName.log"
        if (-not (Test-Path $Log)) {
            Write-Host ("{0,-16} ログが残りませんでした" -f $profileName)
            $failed = $true
            continue
        }
        Copy-Item $Log $dst -Force
        $lines = Get-Content $dst -Encoding utf8

        $parts = foreach ($key in $counters.Keys) {
            $n = @($lines | Select-String -Pattern $counters[$key]).Count
            if ($fatal -contains $key -and $n -gt 0) { $failed = $true }
            "$key=$n"
        }
        if (@($lines | Select-String -SimpleMatch $InitMarker).Count -eq 0) {
            $failed = $true
            Write-Host ("{0,-16} 初期化が終わる前に止まりました ({1:N1} 秒)。下の件数はログの途中までのもの" -f $profileName, $initDoneAt)
        }
        Write-Host ("{0,-16} {1}  ready={2:N1}s" -f $profileName, ($parts -join '  '), $initDoneAt)

        $lines | Select-String -Pattern '\[warning\]' |
            ForEach-Object { ($_.Line -replace '^.*\[warning\]\s*', '') -replace '\d+', 'N' } |
            Group-Object | Sort-Object Count -Descending |
            ForEach-Object { Write-Host ("    {0,4}  {1}" -f $_.Count, $_.Name) }
    }
} finally {
    Pop-Location
    Remove-Item $ConOut, $ConErr -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "ログ: $OutDir"
if ($failed) { exit 1 }
exit 0
