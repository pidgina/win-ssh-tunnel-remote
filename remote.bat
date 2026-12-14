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

function Get-FreePort {
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    $p = $l.LocalEndpoint.Port
    $l.Stop()
    return $p
}

$workDir = Join-Path $env:TEMP "ssh_support_tmp"
$zipPath = Join-Path $env:TEMP "openssh_portable.zip"
$logOut = Join-Path $env:TEMP "pinggy_out.log"
$logErr = Join-Path $env:TEMP "pinggy_err.log"
$khFile = Join-Path $env:TEMP "pinggy_kh"
$askBat = Join-Path $env:TEMP "pinggy_ask.bat"
$proc = $null
$sshdProc = $null

try {
    Remove-Item $workDir, $zipPath, $logOut, $logErr, $khFile, $askBat -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null

    Write-Host "[1/3] Поиск и подготовка изолированного OpenSSH..." -ForegroundColor Cyan
    $sysDir = Join-Path $env:SystemRoot "System32\OpenSSH"
    $sshdExe = Join-Path $sysDir "sshd.exe"
    $sshClient = Join-Path $sysDir "ssh.exe"
    $keygenExe = Join-Path $sysDir "ssh-keygen.exe"
    $sftpExe = Join-Path $sysDir "sftp-server.exe"

    if (-not (Test-Path $sshdExe) -or -not (Test-Path $sftpExe) -or -not (Test-Path $sshClient) -or -not (Test-Path $keygenExe)) {
        try {
            $cap = Get-WindowsCapability -Online -ErrorAction Stop | Where-Object { $_.Name -like "OpenSSH.Server*" }
            if (-not $cap -or $cap.State -ne "Installed") {
                Write-Host "Устанавливаю OpenSSH.Server (может занять 15-30 сек)..."
                Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction Stop | Out-Null
            }
        } catch {
        }
    }

    if (-not (Test-Path $sshdExe) -or -not (Test-Path $sftpExe) -or -not (Test-Path $sshClient) -or -not (Test-Path $keygenExe)) {
        Write-Host "Системный OpenSSH недоступен, качаю портативный OpenSSH (~5 МБ)..." -ForegroundColor Yellow
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $url = "https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip"
        Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -ErrorAction Stop
        $portableDir = Join-Path $workDir "bin"
        Expand-Archive -Path $zipPath -DestinationPath $portableDir -Force -ErrorAction Stop
        $sshdExe = (Get-ChildItem -Path $portableDir -Filter "sshd.exe" -Recurse | Select-Object -First 1).FullName
        $binDir = Split-Path $sshdExe -Parent
        $sshClient = Join-Path $binDir "ssh.exe"
        $keygenExe = Join-Path $binDir "ssh-keygen.exe"
        $sftpExe = Join-Path $binDir "sftp-server.exe"
    }

    Write-Host "[2/3] Запуск защищённого SSH-сервера (только по ключу)..." -ForegroundColor Cyan
    $sshPort = Get-FreePort
    $uiPort = Get-FreePort
    $hostKey = Join-Path $workDir "ssh_host_ed25519_key"
    $authFile = Join-Path $workDir "authorized_keys"
    $sshdCfg = Join-Path $workDir "sshd_config"

    $kgArgs = '-q -t ed25519 -f "' + $hostKey + '" -N ""'
    $kgProc = Start-Process -FilePath $keygenExe -ArgumentList $kgArgs -Wait -WindowStyle Hidden -PassThru
    if ($kgProc.ExitCode -ne 0 -or -not (Test-Path $hostKey)) {
        throw "Не удалось сгенерировать временный ключ хоста sshd."
    }

    Set-Content -Path $authFile -Value $pubKey.Trim() -Encoding ASCII
    $safeUser = $env:USERNAME -replace ' ', '?'
    $cfgLines = @(
        "Port $sshPort"
        "ListenAddress 127.0.0.1"
        "AddressFamily inet"
        "HostKey $hostKey"
        "AuthorizedKeysFile $authFile"
        "PubkeyAuthentication yes"
        "AuthenticationMethods publickey"
        "PasswordAuthentication no"
        "KbdInteractiveAuthentication no"
        "PermitEmptyPasswords no"
        "AllowUsers $safeUser"
        "MaxAuthTries 2"
        "LoginGraceTime 20"
        "StrictModes no"
        "Subsystem sftp `"$sftpExe`""
    )
    Set-Content -Path $sshdCfg -Value $cfgLines -Encoding ASCII

    $sshdProc = Start-Process -FilePath $sshdExe -ArgumentList "-f `"$sshdCfg`" -D" -WindowStyle Hidden -PassThru
    $sshdReady = $false
    for ($i = 0; $i -lt 30; $i++) {
        if ($sshdProc.HasExited) { break }
        try {
            $tcp = [System.Net.Sockets.TcpClient]::new()
            $tcp.Connect("127.0.0.1", $sshPort)
            $tcp.Close()
            $sshdReady = $true
            break
        } catch {
            Start-Sleep -Milliseconds 100
        }
    }
    if (-not $sshdReady) {
        $testOut = & $sshdExe -t -f $sshdCfg 2>&1 | Out-String
        throw "Не удалось запустить изолированный sshd на 127.0.0.1:${sshPort}.`n$testOut"
    }

    Write-Host "[3/3] Поднимаю защищённый туннель..." -ForegroundColor Cyan
    Set-Content -Path $askBat -Value "@echo." -Encoding ASCII
    $env:DISPLAY = "dummy:0"
    $env:SSH_ASKPASS = $askBat
    $env:SSH_ASKPASS_REQUIRE = "force"

    $sshArgs = "-p 443 -T -o StrictHostKeyChecking=no -o UserKnownHostsFile=`"$khFile`" -o PubkeyAuthentication=no -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -R0:127.0.0.1:$sshPort -L 127.0.0.1:${uiPort}:localhost:4300 tcp@a.pinggy.io"
    $proc = Start-Process -FilePath $sshClient -ArgumentList $sshArgs -RedirectStandardOutput $logOut -RedirectStandardError $logErr -WindowStyle Hidden -PassThru

    $tunnelUrl = $null
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$uiPort/urls" -TimeoutSec 1 -ErrorAction Stop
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
    Write-Host " Вход по паролю отключён. Доступ только по SSH-ключу." -ForegroundColor DarkGreen
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "Закройте терминал или нажмите два раза Esc, чтобы оборвать соединение и удалить доступ." -ForegroundColor Gray

    $escCount = 0
    while (-not $proc.HasExited -and -not $sshdProc.HasExited) {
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
    if ($sshdProc -and -not $sshdProc.HasExited) { Stop-Process -Id $sshdProc.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 300
    Remove-Item $workDir, $zipPath, $logOut, $logErr, $khFile, $askBat -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "Готово! Соединение разорвано, временный SSH-сервер и ключи удалены." -ForegroundColor Green
    Start-Sleep -Seconds 2
}
