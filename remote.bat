@echo off
chcp 65001 >nul
set "BAT_PATH=%~f0"
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process -FilePath $env:BAT_PATH -Verb RunAs"
    exit /b
)
set "PS_TMP=%TEMP%\pinggy_support.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines = [IO.File]::ReadAllLines($env:BAT_PATH, [Text.Encoding]::UTF8); $idx = [Array]::IndexOf($lines, '#===PS_START==='); [IO.File]::WriteAllLines($env:PS_TMP, $lines[($idx+1)..($lines.Length-1)], [Text.UTF8Encoding]::new($true))"
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS_TMP%"
if %errorlevel% neq 0 pause
del "%PS_TMP%" >nul 2>&1
exit /b
#===PS_START===
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$Host.UI.RawUI.WindowTitle = "Удалённая поддержка (SSH + Pinggy)"

# Вставьте сюда ваш публичный SSH-ключ (например, содержимое ~/.ssh/id_ed25519.pub)
$pubKey = "ssh-ed25519 AAAA... REPLACE_WITH_YOUR_PUBLIC_KEY"

if ($pubKey -match "REPLACE_WITH_YOUR_PUBLIC_KEY") {
    Write-Host "Ошибка: сначала укажите свой публичный SSH-ключ в переменной `$pubKey внутри этого файла." -ForegroundColor Red
    Read-Host "Нажмите Enter для выхода"
    exit 1
}

$adminAuth = "C:\ProgramData\ssh\administrators_authorized_keys"
$userSshDir = Join-Path $env:USERPROFILE ".ssh"
$userAuth = Join-Path $userSshDir "authorized_keys"
$logOut = Join-Path $env:TEMP "pinggy_out.log"
$logErr = Join-Path $env:TEMP "pinggy_err.log"
$khFile = Join-Path $env:TEMP "pinggy_kh"
$askBat = Join-Path $env:TEMP "pinggy_ask.bat"
$portableDir = Join-Path $env:TEMP "openssh_portable"
$zipPath = Join-Path $env:TEMP "openssh_portable.zip"
$proc = $null
$sshdProc = $null
$usePortable = $false
$sshPort = 22
$sshClient = "ssh.exe"

try {
    Write-Host "[1/3] Проверка и запуск OpenSSH Server..." -ForegroundColor Cyan
    try {
        $cap = Get-WindowsCapability -Online -ErrorAction Stop | Where-Object { $_.Name -like "OpenSSH.Server*" }
        if (-not $cap -or $cap.State -ne "Installed") {
            Write-Host "Устанавливаю OpenSSH.Server (может занять 15-30 сек)..."
            Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction Stop | Out-Null
        }
        Set-Service -Name sshd -StartupType Manual -ErrorAction Stop
        Start-Service sshd -ErrorAction Stop
    } catch {
        $usePortable = $true
        $sshPort = 2222
        Write-Host "Системный OpenSSH недоступен, качаю портативный OpenSSH (~5 МБ)..." -ForegroundColor Yellow
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $url = "https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip"
        Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -ErrorAction Stop
        Remove-Item $portableDir -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -Path $zipPath -DestinationPath $portableDir -Force -ErrorAction Stop
        $sshdExe = (Get-ChildItem -Path $portableDir -Filter "sshd.exe" -Recurse | Select-Object -First 1).FullName
        $binDir = Split-Path $sshdExe -Parent
        $sshClient = Join-Path $binDir "ssh.exe"
        $keygenExe = Join-Path $binDir "ssh-keygen.exe"
        $sftpExe = Join-Path $binDir "sftp-server.exe"
        $hostKey = Join-Path $portableDir "ssh_host_ed25519_key"
        $portableAuth = Join-Path $portableDir "authorized_keys"
        $sshdCfg = Join-Path $portableDir "sshd_config"

        Start-Process -FilePath $keygenExe -ArgumentList "-t ed25519 -f `"$hostKey`" -N `"`"`"" -Wait -WindowStyle Hidden
        Set-Content -Path $portableAuth -Value $pubKey -Encoding ASCII
        $cfgLines = @(
            "Port $sshPort"
            "ListenAddress 127.0.0.1"
            "HostKey $hostKey"
            "AuthorizedKeysFile $portableAuth"
            "PubkeyAuthentication yes"
            "PasswordAuthentication no"
            "StrictModes no"
            "Subsystem sftp `"$sftpExe`""
        )
        Set-Content -Path $sshdCfg -Value $cfgLines -Encoding ASCII
        $sshdProc = Start-Process -FilePath $sshdExe -ArgumentList "-f `"$sshdCfg`" -D" -WindowStyle Hidden -PassThru
    }

    Write-Host "[2/3] Настройка временного ключа доступа..." -ForegroundColor Cyan
    if (-not $usePortable) {
        New-Item -ItemType Directory -Force -Path "C:\ProgramData\ssh" | Out-Null
        $curAdmin = if (Test-Path $adminAuth) { Get-Content $adminAuth -ErrorAction SilentlyContinue } else { @() }
        if ($curAdmin -notcontains $pubKey) {
            Add-Content -Path $adminAuth -Value $pubKey
        }
        icacls $adminAuth /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null

        New-Item -ItemType Directory -Force -Path $userSshDir | Out-Null
        $curUser = if (Test-Path $userAuth) { Get-Content $userAuth -ErrorAction SilentlyContinue } else { @() }
        if ($curUser -notcontains $pubKey) {
            Add-Content -Path $userAuth -Value $pubKey
        }
    }

    Write-Host "[3/3] Поднимаю защищённый туннель..." -ForegroundColor Cyan
    Remove-Item $logOut, $logErr -Force -ErrorAction SilentlyContinue
    Set-Content -Path $askBat -Value "@echo." -Encoding ASCII
    $env:DISPLAY = "dummy:0"
    $env:SSH_ASKPASS = $askBat
    $env:SSH_ASKPASS_REQUIRE = "force"

    $sshArgs = "-p 443 -T -o StrictHostKeyChecking=no -o UserKnownHostsFile=`"$khFile`" -o PubkeyAuthentication=no -o ServerAliveInterval=30 -R0:localhost:$sshPort -L 14300:localhost:4300 tcp@a.pinggy.io"
    $proc = Start-Process -FilePath $sshClient -ArgumentList $sshArgs -RedirectStandardOutput $logOut -RedirectStandardError $logErr -WindowStyle Hidden -PassThru

    $tunnelUrl = $null
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $resp = Invoke-RestMethod -Uri "http://127.0.0.1:14300/urls" -TimeoutSec 1 -ErrorAction Stop
            if ($resp.urls -and $resp.urls[0] -match 'tcp://([a-zA-Z0-9\.\-]+):(\d+)') {
                $tunnelHost = $Matches[1]
                $tunnelPort = $Matches[2]
                $tunnelUrl = "ssh $($env:USERNAME)@$tunnelHost -p $tunnelPort"
                break
            }
        } catch {
        }
        if ($proc.HasExited) { break }
    }

    Clear-Host
    Write-Host "============================================================" -ForegroundColor Green
    if ($tunnelUrl) {
        try { Set-Clipboard -Value $tunnelUrl } catch {}
        Write-Host " Передайте эту команду мастеру (уже скопирована в буфер):" -ForegroundColor White
        Write-Host ""
        Write-Host "   $tunnelUrl" -ForegroundColor Yellow
    } else {
        Write-Host " Не удалось автоматически разобрать адрес. Вывод Pinggy:" -ForegroundColor Red
        $outTxt = if (Test-Path $logOut) { Get-Content $logOut -Raw -ErrorAction SilentlyContinue } else { "" }
        $errTxt = if (Test-Path $logErr) { Get-Content $logErr -Raw -ErrorAction SilentlyContinue } else { "" }
        Write-Host "$outTxt`n$errTxt"
        Write-Host " Имя пользователя: $($env:USERNAME)" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "Закройте терминал или нажмите два раза Esc, чтобы оборвать соединение и удалить доступ." -ForegroundColor Gray

    $escCount = 0
    while (-not $proc.HasExited) {
        if ($Host.UI.RawUI.KeyAvailable) {
            $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
            if ($key.VirtualKeyCode -eq 27) {
                $escCount++
                if ($escCount -eq 1) {
                    Write-Host "Нажмите Esc ещё раз для отключения и очистки..." -ForegroundColor DarkYellow
                } elseif ($escCount -ge 2) {
                    break
                }
            } else {
                $escCount = 0
            }
        }
        Start-Sleep -Milliseconds 100
    }
} catch {
    Write-Host ""
    Write-Host "Ошибка: $_" -ForegroundColor Red
    Read-Host "Нажмите Enter для выхода"
} finally {
    Write-Host ""
    Write-Host "Обрываю соединение и удаляю временный доступ..." -ForegroundColor Cyan
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }

    if ($usePortable) {
        if ($sshdProc -and -not $sshdProc.HasExited) { Stop-Process -Id $sshdProc.Id -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 300
        Remove-Item $portableDir, $zipPath -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        if (Test-Path $adminAuth) {
            $filtered = Get-Content $adminAuth -ErrorAction SilentlyContinue | Where-Object { $_ -ne $pubKey }
            if ($filtered) { Set-Content $adminAuth $filtered } else { Remove-Item $adminAuth -Force -ErrorAction SilentlyContinue }
        }
        if (Test-Path $userAuth) {
            $filtered = Get-Content $userAuth -ErrorAction SilentlyContinue | Where-Object { $_ -ne $pubKey }
            if ($filtered) { Set-Content $userAuth $filtered } else { Remove-Item $userAuth -Force -ErrorAction SilentlyContinue }
        }
        Stop-Service sshd -ErrorAction SilentlyContinue
    }

    Remove-Item $logOut, $logErr, $khFile, $askBat -Force -ErrorAction SilentlyContinue
    Write-Host "Готово! Соединение разорвано, ключ удалён, SSH остановлен." -ForegroundColor Green
    Start-Sleep -Seconds 2
}
