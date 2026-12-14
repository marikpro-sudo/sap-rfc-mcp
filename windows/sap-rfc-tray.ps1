$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\SAP_RFC_MCP_Tray', [ref]$created)
if (-not $created) { $mutex.Dispose(); exit }
$script:server = $null
$script:previousStatus = ''
$logDir = Join-Path $PSScriptRoot 'logs'
$config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
# mode 'task': the server runs as a Windows scheduled task; the tray only shows status and controls the task.
$script:taskMode = ($config.PSObject.Properties.Name -contains 'mode') -and ($config.mode -eq 'task')
if ($script:taskMode) {
    $script:taskName = [string]$config.taskName
    $script:port = [int]$config.port
    if ($config.PSObject.Properties.Name -contains 'logDir' -and $config.logDir) { $logDir = [string]$config.logDir }
}
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$icon = New-Object System.Windows.Forms.NotifyIcon
$icon.Icon = [System.Drawing.SystemIcons]::Application
$icon.Text = 'SAP RFC MCP'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$status = $menu.Items.Add('Запуск...')
$status.Enabled = $false
[void]$menu.Items.Add('-')
$logs = $menu.Items.Add('Открыть журнал')
$restart = $menu.Items.Add('Перезапустить сервер')
$quit = $menu.Items.Add('Выход — остановить сервер')
$icon.ContextMenuStrip = $menu
$icon.Visible = $true
$context = New-Object System.Windows.Forms.ApplicationContext
function Write-LauncherLog([string]$message) {
    Add-Content -LiteralPath (Join-Path $logDir 'launcher.log') -Value "$(Get-Date -Format o) $message" -Encoding UTF8
}
function Stop-Server {
    if ($script:server -and -not $script:server.HasExited) {
        $script:server.Kill()
        [void]$script:server.WaitForExit(5000)
    }
    if ($script:server) { $script:server.Dispose(); $script:server = $null }
}
function Start-Server {
    try {
        Stop-Server
        foreach ($name in @('server.log', 'error.log')) {
            $path = Join-Path $logDir $name
            if (Test-Path -LiteralPath $path) { Move-Item -LiteralPath $path -Destination ($path + '.previous') -Force }
        }
        $env:PYTHONIOENCODING = 'utf-8'
        $env:PYTHONUNBUFFERED = '1'
        $script:server = Start-Process -FilePath $config.python -ArgumentList ('-u "' + $config.server + '"') -WorkingDirectory (Split-Path -Parent $config.server) -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logDir 'server.log') -RedirectStandardError (Join-Path $logDir 'error.log') -PassThru
        Write-LauncherLog "Started PID $($script:server.Id)"
    } catch {
        Write-LauncherLog $_.Exception.Message
        $icon.ShowBalloonTip(5000, 'SAP RFC MCP', 'Ошибка запуска. Откройте журнал через меню значка.', [System.Windows.Forms.ToolTipIcon]::Error)
    }
}

# Task mode: Task Scheduler and the port table are queried in a background runspace, never on the UI thread,
# and without WMI. Get-ScheduledTask, Get-NetTCPConnection and Start-/Stop-ScheduledTask go through WMI and
# wait for as long as the WMI service does not answer; run on the UI thread, they froze the menu with it.
$taskWorker = {
    param([string]$taskName, [int]$port, [string]$action)
    $ErrorActionPreference = 'Stop'
    function Get-PortOwner {
        # A listening socket has no remote end (0.0.0.0:0 or [::]:0). The state column is localized, so it is not matched.
        $lines = & netstat.exe -ano
        if ($LASTEXITCODE -ne 0) { throw "netstat завершился с кодом $LASTEXITCODE" }
        foreach ($line in $lines) {
            if ($line -match '^\s*TCP\s+\S+:(\d+)\s+(?:0\.0\.0\.0|\[::\]):0\s+.+\s(\d+)\s*$' -and [int]$Matches[1] -eq $port) { return [int]$Matches[2] }
        }
        return $null
    }
    $service = New-Object -ComObject Schedule.Service
    try {
        $service.Connect()
        $task = $null
        try { $task = $service.GetFolder('\').GetTask($taskName) }
        catch {
            # 0x80070002 / 0x80070003: no such task or folder. Anything else (access, service down) is a real error.
            $e = $_.Exception
            while ($e -and $e.HResult -notin @(-2147024894, -2147024893)) { $e = $e.InnerException }
            if (-not $e) { throw }
        }
        if ($action -eq 'status') {
            if (-not $task) { return [pscustomobject]@{ ok = $false; label = "Задача '$taskName' не найдена"; serverPid = $null } }
            $owner = Get-PortOwner
            if ($owner) { return [pscustomobject]@{ ok = $true; label = "Сервер работает (порт $port)"; serverPid = $owner } }
            # IRegisteredTask.State 4 = running.
            if ($task.State -eq 4) { return [pscustomobject]@{ ok = $false; label = "Задача запущена, порт $port не отвечает"; serverPid = $null } }
            return [pscustomobject]@{ ok = $false; label = 'Сервер остановлен'; serverPid = $null }
        }
        if (-not $task) { throw "задача '$taskName' не найдена" }
        if ($action -in @('stop', 'restart')) {
            # Stopping the task ends only cmd.exe and python.exe can keep the port, so stop whatever still holds it.
            # Stop() fails when the task is not running; the port check below decides whether the server stopped.
            try { $task.Stop(0) } catch { }
            for ($i = 0; ; $i++) {
                $owner = Get-PortOwner
                if (-not $owner) { break }
                if ($i -eq 10) { throw "порт $port всё ещё занят процессом PID $owner" }
                if ($i -eq 3) { Stop-Process -Id $owner -Force -ErrorAction SilentlyContinue }
                Start-Sleep -Milliseconds 500
            }
        }
        if ($action -in @('start', 'restart')) { [void]$task.Run($null) }
        return [pscustomobject]@{ error = $null }
    } catch {
        return [pscustomobject]@{ error = $_.Exception.Message }
    } finally {
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($service)
    }
}
$script:check = $null
$script:action = $null
$script:nextCheck = [datetime]::MinValue
$script:actionFinished = [datetime]::MinValue
$script:wasRunning = $false
$actionNames = @{ start = 'запуск'; stop = 'остановка'; restart = 'перезапуск' }
$actionVerbs = @{ start = 'запустить'; stop = 'остановить'; restart = 'перезапустить' }
function Start-Worker([string]$action) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $script:pool
    [void]$ps.AddScript($taskWorker.ToString()).AddArgument($script:taskName).AddArgument($script:port).AddArgument($action)
    return @{ ps = $ps; handle = $ps.BeginInvoke(); started = Get-Date; action = $action }
}
function Receive-Worker($job) {
    try {
        $out = $job.ps.EndInvoke($job.handle)
        if ($out.Count -gt 0) { return $out[$out.Count - 1] }
        return [pscustomobject]@{ error = 'фоновая проверка не вернула результат' }
    } catch {
        return [pscustomobject]@{ error = $_.Exception.Message }
    } finally {
        $job.ps.Dispose()
    }
}
# $known: the check answered. A check that failed or hangs says nothing about the server itself.
function Set-TaskStatus([string]$label, [bool]$ok, $serverPid, [bool]$known) {
    $label = ($label -replace '\s+', ' ').Trim()
    if ($label.Length -gt 100) { $label = $label.Substring(0, 97) + '...' }
    $status.Text = $label
    $tip = "SAP RFC MCP: $label"
    $icon.Text = $tip.Substring(0, [Math]::Min(63, $tip.Length))
    $icon.Icon = if ($ok) { [System.Drawing.SystemIcons]::Information } else { [System.Drawing.SystemIcons]::Warning }
    if ($label -ne $script:previousStatus) {
        @{ trayPid = $PID; serverPid = $serverPid; status = $label; mode = 'task'; updated = (Get-Date -Format o) } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'status.json') -Encoding UTF8
        $script:previousStatus = $label
    }
    if ($known) {
        if ($script:wasRunning -and -not $ok) { $icon.ShowBalloonTip(5000, 'SAP RFC MCP', 'Сервер перестал отвечать. Проверьте журнал ошибок.', [System.Windows.Forms.ToolTipIcon]::Warning) }
        $script:wasRunning = $ok
    }
}
function Update-TaskStatus {
    $now = Get-Date
    if ($script:action -and $script:action.handle.IsCompleted) {
        $done = $script:action
        $script:action = $null
        $r = Receive-Worker $done
        if ($r.error) {
            Write-LauncherLog "Task action $($done.action) failed: $($r.error)"
            $icon.ShowBalloonTip(5000, 'SAP RFC MCP', "Не удалось $($actionVerbs[$done.action]) сервер: $($r.error)", [System.Windows.Forms.ToolTipIcon]::Error)
        } else {
            Write-LauncherLog "Task action: $($done.action)"
        }
        foreach ($item in $script:actionItems) { $item.Enabled = $true }
        # The server stopped on request: no "stopped responding" balloon for that.
        $script:wasRunning = $false
        $script:actionFinished = $now
        $script:nextCheck = $now
    }
    if ($script:check -and $script:check.handle.IsCompleted) {
        $done = $script:check
        $script:check = $null
        $r = Receive-Worker $done
        # A check that started before the last action finished shows the state from before that action.
        if (-not $script:action -and $done.started -ge $script:actionFinished) {
            if ($r.error) { Set-TaskStatus "Не удалось проверить состояние: $($r.error)" $false $null $false }
            else { Set-TaskStatus $r.label $r.ok $r.serverPid $true }
        }
    }
    if ($script:action) {
        $status.Text = "Выполняется $($actionNames[$script:action.action]) сервера ($([int]($now - $script:action.started).TotalSeconds) с)..."
        return
    }
    if ($script:check) {
        # Only one check at a time: a hung check is reported, not piled up.
        if (($now - $script:check.started).TotalSeconds -ge 15) { Set-TaskStatus 'Проверка состояния не отвечает' $false $null $false }
        return
    }
    if ($now -ge $script:nextCheck) {
        $script:check = Start-Worker 'status'
        $script:nextCheck = $now.AddSeconds(3)
    }
}
function Start-TaskAction([string]$action) {
    if ($script:action) { return }
    foreach ($item in $script:actionItems) { $item.Enabled = $false }
    $script:action = Start-Worker $action
    Update-TaskStatus
}
function Update-Status {
    if ($script:taskMode) { Update-TaskStatus; return }
    $running = $script:server -and -not $script:server.HasExited
    $label = if ($running) { 'Процесс сервера запущен' } else { 'Сервер остановлен' }
    $status.Text = $label
    $icon.Text = "SAP RFC MCP: $label"
    $icon.Icon = if ($running) { [System.Drawing.SystemIcons]::Information } else { [System.Drawing.SystemIcons]::Warning }
    if ($label -ne $script:previousStatus) {
        $serverId = if ($running) { $script:server.Id } else { $null }
        @{ trayPid = $PID; serverPid = $serverId; status = $label; updated = (Get-Date -Format o) } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'status.json') -Encoding UTF8
        if (-not $running -and $script:previousStatus) { $icon.ShowBalloonTip(5000, 'SAP RFC MCP', 'Сервер остановился. Проверьте журнал ошибок.', [System.Windows.Forms.ToolTipIcon]::Warning) }
        $script:previousStatus = $label
    }
}
$logs.Add_Click({ Start-Process explorer.exe -ArgumentList ('"' + $logDir + '"') })
$icon.Add_DoubleClick({ Start-Process explorer.exe -ArgumentList ('"' + $logDir + '"') })
if ($script:taskMode) {
    $quit.Text = 'Скрыть значок (сервер продолжит работу)'
    $startItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Запустить сервер'
    $stopItem = New-Object System.Windows.Forms.ToolStripMenuItem 'Остановить сервер'
    $menu.Items.Insert($menu.Items.IndexOf($restart), $startItem)
    $menu.Items.Insert($menu.Items.IndexOf($restart) + 1, $stopItem)
    $script:actionItems = @($startItem, $stopItem, $restart)
    $startItem.Add_Click({ Start-TaskAction 'start' })
    $stopItem.Add_Click({ Start-TaskAction 'stop' })
    $restart.Add_Click({ Start-TaskAction 'restart' })
    # One runspace for status checks and one for a start/stop/restart, so an action never waits for a check.
    $script:pool = [runspacefactory]::CreateRunspacePool(1, 2)
    $script:pool.Open()
} else {
    $restart.Add_Click({ Start-Server; Update-Status })
}
$quit.Add_Click({ $context.ExitThread() })
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    try { Update-Status }
    catch { Write-LauncherLog "Status update failed: $($_.Exception.Message)" }
})
try {
    if (-not $script:taskMode) { Start-Server }
    Update-Status
    $timer.Start()
    [System.Windows.Forms.Application]::Run($context)
} catch {
    Write-LauncherLog $_.Exception.ToString()
} finally {
    $timer.Stop(); $timer.Dispose()
    if (-not $script:taskMode) { Stop-Server }
    $icon.Visible = $false
    $icon.Dispose(); $menu.Dispose(); $context.Dispose()
    Remove-Item -LiteralPath (Join-Path $PSScriptRoot 'status.json') -ErrorAction SilentlyContinue
    $mutex.ReleaseMutex(); $mutex.Dispose()
}
# A background check may still be waiting on Task Scheduler or netstat: do not let it keep the process alive.
[Environment]::Exit(0)
