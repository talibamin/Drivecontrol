<# :
@echo off
set "SELF=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -STA -Command "iex (Get-Content -Raw -LiteralPath $env:SELF)"
if errorlevel 1 pause
exit /b
#>
# Darwin Motion 900 - HVLS fan test panel (Modbus RTU, 9600 8N1, slave 1)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

#region UPDATE
# Offers the newer file from GitHub at startup, before the drive is connected
$UpdateUrl = "https://raw.githubusercontent.com/talibamin/Drivecontrol/main/DriveControl.bat"
function Update-App {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $request = [Net.WebRequest]::Create($UpdateUrl)
        $request.Timeout = 5000
        $response = $request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $new = $reader.ReadToEnd().Replace("`r`n", "`n")
        $reader.Close()
        $response.Close()
    } catch { return }   # no internet or no file: keep the present version

    $old = [System.IO.File]::ReadAllText($env:SELF).Replace("`r`n", "`n")
    if ($new.TrimEnd() -ceq $old.TrimEnd()) { return }
    # reject a wrong or half downloaded file
    if (-not ($new.StartsWith("<# :") -and $new.TrimEnd().EndsWith('$form.ShowDialog()'))) { return }
    try { $null = [scriptblock]::Create($new) } catch { return }

    if ([System.Windows.Forms.MessageBox]::Show("A new version is available. Install it now?", "Update", "YesNo", "Question", "Button2") -ne "Yes") { return }
    try {
        Copy-Item -LiteralPath $env:SELF -Destination "$($env:SELF).bak" -Force
        [System.IO.File]::WriteAllText($env:SELF, $new.Replace("`n", "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        $null = [System.Windows.Forms.MessageBox]::Show("Update failed: $($_.Exception.Message)", "Update", "OK", "Warning")
        return
    }
    Start-Process -FilePath $env:SELF
    exit
}
Update-App
#endregion UPDATE

#region LOGIC
$script:port = $null
$script:slave = 1
$inv = [System.Globalization.CultureInfo]::InvariantCulture

# Fan presets from the "DARWIN DRIVE PARAMETERS FOR HVLS FAN" sheet
$Models = [ordered]@{
    "24 FT" = @{ kw = 1.5; amp = 6; hz = 25.66; rpm = 55 }
    "20 FT" = @{ kw = 1.1; amp = 5; hz = 28;    rpm = 60 }
    "18 FT" = @{ kw = 1.1; amp = 5; hz = 32.66; rpm = 70 }
    "16 FT" = @{ kw = 1.1; amp = 5; hz = 35;    rpm = 75 }
    "14 FT" = @{ kw = 1;   amp = 5; hz = 42;    rpm = 90 }
    "12 FT" = @{ kw = 1;   amp = 4; hz = 44.33; rpm = 95 }
    "10 FT" = @{ kw = 0.8; amp = 4; hz = 53.66; rpm = 115 }
    "8 FT"  = @{ kw = 0.8; amp = 4; hz = 60.66; rpm = 130 }
}

# Code, name, preset key or fixed value, multiplier for Modbus (0 = detect from drive)
$ParamDefs = @(
    @{ code = "F8.06"; name = "Motor type (2 = PMSM)";  fixed = 2;   mult = 1 }
    @{ code = "F8.00"; name = "Rated power (kW)";       key = "kw";  mult = 10 }
    @{ code = "F8.01"; name = "Rated voltage (V)";      fixed = 200; mult = 1 }
    @{ code = "F8.02"; name = "Rated current (A)";      key = "amp"; mult = 100 }
    @{ code = "F0.09"; name = "Upper limit (Hz)";       key = "hz";  mult = 0 }
    @{ code = "F8.03"; name = "Rated frequency (Hz)";   key = "hz";  mult = 0 }
    @{ code = "F8.04"; name = "Rated speed (RPM)";      key = "rpm"; mult = 1 }
    @{ code = "F0.04"; name = "Acceleration time (s)";  fixed = 60;  mult = 10 }
    @{ code = "F0.05"; name = "Deceleration time (s)";  fixed = 60;  mult = 10 }
    @{ code = "F0.13"; name = "Carrier frequency (kHz)";fixed = 8;   mult = 10 }
    @{ code = "F0.14"; name = "Direction (0 or 1)";     fixed = 0;   mult = 1 }
    @{ code = "F0.00"; name = "Command source (2 = PC)";fixed = 2;   mult = 1 }
    @{ code = "F0.01"; name = "Speed source (PC)";      fixed = 8;   mult = 1 }
)

$FaultNames = @{
    1="Inverter unit protection"; 2="Overcurrent (accelerating)"; 3="Overcurrent (decelerating)"; 4="Overcurrent (constant speed)"
    5="Overvoltage (accelerating)"; 6="Overvoltage (decelerating)"; 7="Overvoltage (constant speed)"; 8="Control power fault"
    9="Undervoltage"; 10="Inverter overload"; 11="Motor overload"; 12="Input phase loss"; 13="Output phase loss"
    14="Module overheat"; 15="External fault"; 16="Communication fault"; 17="Contactor fault"; 18="Current detection fault"
    19="Motor autotune fault (check motor data and motor cable)"; 21="EEPROM write fault"; 22="Drive hardware fault"
    23="Short circuit to ground"; 40="Current limit fault"; 42="Speed deviation too large"
}
function Get-FaultText([int]$code) {
    if ($code -eq 0) { return "none" }
    $n = $FaultNames[$code]
    if (-not $n) { $n = "see manual" }
    return "Err$code - $n"
}

function Get-Address([string]$code) {
    $p = $code.Substring(1).Split(".")
    return 0xF000 + [int]$p[0] * 256 + [int]$p[1]
}

function Get-Crc([byte[]]$data, [int]$len) {
    $crc = 0xFFFF
    for ($i = 0; $i -lt $len; $i++) {
        $crc = $crc -bxor $data[$i]
        for ($b = 0; $b -lt 8; $b++) {
            if ($crc -band 1) { $crc = ($crc -shr 1) -bxor 0xA001 } else { $crc = $crc -shr 1 }
        }
    }
    return $crc
}

function Read-Exact([byte[]]$buf, [int]$offset, [int]$count) {
    while ($count -gt 0) {
        $n = $script:port.Read($buf, $offset, $count)
        $offset += $n
        $count -= $n
    }
}

# Function 3 (read) or 6 (write one register); returns the checked reply
function Send-Modbus([int]$func, [int]$addr, [int]$value) {
    $req = New-Object byte[] 8
    $req[0] = $script:slave
    $req[1] = $func
    $req[2] = ($addr -shr 8) -band 0xFF
    $req[3] = $addr -band 0xFF
    $req[4] = ($value -shr 8) -band 0xFF
    $req[5] = $value -band 0xFF
    $crc = Get-Crc $req 6
    $req[6] = $crc -band 0xFF
    $req[7] = ($crc -shr 8) -band 0xFF

    $script:port.DiscardInBuffer()
    $script:port.Write($req, 0, 8)

    $res = New-Object byte[] 256
    Read-Exact $res 0 3
    if ($res[1] -band 0x80) { $total = 5 }
    elseif ($func -eq 3) { $total = 5 + $res[2] }
    else { $total = 8 }
    Read-Exact $res 3 ($total - 3)

    $check = Get-Crc $res ($total - 2)
    if (($res[$total - 2] -ne ($check -band 0xFF)) -or ($res[$total - 1] -ne (($check -shr 8) -band 0xFF))) { throw "Bad reply (CRC error)" }
    if ($res[0] -ne $script:slave) { throw "Reply from wrong address" }
    if ($res[1] -band 0x80) { throw "Drive refused (code $($res[2]))" }
    return ,$res
}

function Read-Regs([int]$addr, [int]$count) {
    $r = Send-Modbus 3 $addr $count
    $v = New-Object int[] $count
    for ($i = 0; $i -lt $count; $i++) { $v[$i] = [int]$r[3 + 2 * $i] * 256 + [int]$r[4 + 2 * $i] }
    return ,$v
}

function Read-Reg([int]$addr) { $v = Read-Regs $addr 1; return $v[0] }
function Write-Reg([int]$addr, [int]$value) { $null = Send-Modbus 6 $addr $value }
function To-Signed([int]$v) { if ($v -gt 32767) { return $v - 65536 }; return $v }

# Hz parameters may be stored with 1 or 2 decimals: find out from the present value
function Get-HzMult([int]$raw) { if ($raw -ge 1000) { return 100 }; return 10 }

# Writes the values (hashtable code -> number) and reads each one back.
# Returns a list of @{ code; set; actual; ok; error }
function Invoke-Load($values, [bool]$factoryReset, [scriptblock]$progress) {
    # Safety check of the address map: F7.00 must be slave address 1, F7.01 must be 0 (9600)
    if (((Read-Reg 0xF700) -ne 1) -or ((Read-Reg 0xF701) -ne 0)) { throw "Parameter addresses do not match this drive. Nothing was written." }
    $state = Read-Reg 0x1000
    if ($state -ne 3) { throw "Stop the motor before loading parameters." }
    if ($factoryReset) {
        & $progress "Factory reset (F0.24 = 1)..."
        Write-Reg (Get-Address "F0.24") 1
        Start-Sleep -Seconds 5
    }
    $mults = @{}
    foreach ($d in $ParamDefs) {
        if ($d.mult -eq 0) { $mults[$d.code] = Get-HzMult (Read-Reg (Get-Address $d.code)) }
        else { $mults[$d.code] = $d.mult }
    }
    $results = @()
    foreach ($d in $ParamDefs) {
        $code = $d.code
        & $progress "Writing $code..."
        $raw = [int][Math]::Round([double]$values[$code] * $mults[$code])
        $err = ""
        try { Write-Reg (Get-Address $code) $raw; Start-Sleep -Milliseconds 100 } catch { $err = $_.Exception.Message }
        $results += @{ code = $code; set = [double]$values[$code]; raw = $raw; mult = $mults[$code]; actual = $null; ok = $false; error = $err }
    }
    foreach ($r in $results) {
        try {
            $back = Read-Reg (Get-Address $r.code)
            $r.actual = $back / $r.mult
            $r.ok = ($back -eq $r.raw)
        } catch { $r.error = $_.Exception.Message }
    }
    return ,$results
}

# Decides the autotune result from one poll. Returns "busy", "ok" or "fail: reason"
function Test-Tune($t, [int]$state, [int]$fault, [int]$f807, [int[]]$motor, [double]$seconds) {
    if ($fault -ne 0) { return "fail: $(Get-FaultText $fault)" }
    if ($state -ne 3) { $t.ran = $true }
    if (($motor -join ",") -ne ($t.before -join ",")) { $t.changed = $true }
    if ($state -eq 3 -and $f807 -eq 0 -and $seconds -ge 5 -and ($t.ran -or $t.changed)) { return "ok" }
    if ($t.ran -and $state -eq 3 -and $f807 -ne 0 -and $seconds -ge 5) {
        $t.idle++
        if ($t.idle -ge 10) { return "fail: motor stopped but autotune did not complete" }
    } else { $t.idle = 0 }
    if (-not $t.ran -and -not $t.changed -and $seconds -ge $t.startLimit) { return "fail: autotune did not start" }
    if ($seconds -ge 600) { return "fail: timeout (10 minutes)" }
    return "busy"
}
# Graph only while running or accelerating: nothing while stopping or slowing down
function Test-Record([int]$state, [bool]$stopping, [double]$hz, [double]$prevHz, [double]$target) {
    if ($state -eq 3 -or $stopping -or $hz -le 0) { return $false }
    if ($hz -lt $prevHz - 0.05 -and [Math]::Abs($hz - $target) -gt 0.3) { return $false }
    return $true
}

# Extra monitoring values are read one by one, so a missing one cannot blank the screen
$script:missing = @{}
function Read-Optional([int]$addr) {
    if ($script:missing[$addr] -ge 3) { return $null }
    try { $v = Read-Reg $addr; $script:missing[$addr] = 0; return (To-Signed $v) }
    catch { $script:missing[$addr] = 1 + $script:missing[$addr]; return $null }
}
function Scale($v, [double]$div) { if ($null -eq $v) { return "n/a" }; return $v / $div }
#endregion LOGIC

# ---------------- screen ----------------
$script:step = 1          # 1 confirm, 2 load, 3 autotune, 4 run
$script:model = $null
$script:results = @()
$script:tune = $null
$script:tuneText = "Not done"
$script:tuned = @{}
$script:pct = 20
$script:samples = New-Object System.Collections.ArrayList
$script:records = [ordered]@{}
$script:sample = $null
$script:lastFault = 0
$script:stopping = $false
$script:prevHz = 0

$form = New-Object System.Windows.Forms.Form
$form.Text = "Darwin 900 - HVLS Fan Test Panel"
$form.ClientSize = New-Object System.Drawing.Size(1180, 690)
$form.StartPosition = "CenterScreen"
$form.AutoScroll = $true
$form.WindowState = "Maximized"

function New-Ctl($type, $text, $x, $y, $w, $h, $size, $parent) {
    $c = New-Object "System.Windows.Forms.$type"
    $c.Text = $text
    $c.SetBounds($x, $y, $w, $h)
    $c.Font = New-Object System.Drawing.Font("Segoe UI", $size)
    if (-not $parent) { $parent = $form }
    $parent.Controls.Add($c)
    return $c
}

function New-Grid($x, $y, $w, $h) {
    $g = New-Object System.Windows.Forms.DataGridView
    $g.SetBounds($x, $y, $w, $h)
    $g.AllowUserToAddRows = $false
    $g.AllowUserToDeleteRows = $false
    $g.AllowUserToResizeRows = $false
    $g.RowHeadersVisible = $false
    $g.AutoSizeColumnsMode = "Fill"
    $g.BackgroundColor = [System.Drawing.Color]::White
    $form.Controls.Add($g)
    return $g
}

# --- left column: connection, model, parameters, steps
$null = New-Ctl Label "COM port" 10 14 70 24 10
$cmbPort = New-Ctl ComboBox "" 82 10 90 28 10
$cmbPort.DropDownStyle = "DropDownList"
foreach ($p in [System.IO.Ports.SerialPort]::GetPortNames()) { $null = $cmbPort.Items.Add($p) }
if ($cmbPort.Items.Contains("COM5")) { $cmbPort.SelectedItem = "COM5" } elseif ($cmbPort.Items.Count) { $cmbPort.SelectedIndex = 0 }
$btnConnect = New-Ctl Button "Connect" 182 8 100 32 10
$null = New-Ctl Label "Job / motor no." 292 14 110 24 10
$txtJob = New-Ctl TextBox "" 402 10 58 28 10

$modelButtons = @()
$i = 0
foreach ($name in $Models.Keys) {
    $b = New-Ctl Button $name (10 + ($i % 4) * 114) (48 + [Math]::Floor($i / 4) * 36) 108 32 11
    $b.Tag = $name
    $modelButtons += $b
    $i++
}

$grid = New-Grid 10 126 450 340
$null = $grid.Columns.Add("code", "Code")
$null = $grid.Columns.Add("name", "Parameter")
$null = $grid.Columns.Add("set", "Set value")
$null = $grid.Columns.Add("drive", "In drive")
$grid.Columns[0].FillWeight = 40
$grid.Columns[1].FillWeight = 130
$grid.Columns[2].FillWeight = 55
$grid.Columns[3].FillWeight = 55
foreach ($k in 0, 1, 3) { $grid.Columns[$k].ReadOnly = $true }
foreach ($c in $grid.Columns) { $c.SortMode = "NotSortable" }
foreach ($d in $ParamDefs) { $null = $grid.Rows.Add($d.code, $d.name, "", "") }

$chkReset = New-Ctl CheckBox "Factory reset first (F0.24 = 1)" 10 472 250 24 10
$chkReset.Checked = $true
$chkKeypad = New-Ctl CheckBox "Start autotune with keypad RUN" 10 498 250 24 10
$null = New-Ctl Label "Autotune type" 268 472 100 22 10
$cmbTune = New-Ctl ComboBox "" 268 496 192 28 10
$cmbTune.DropDownStyle = "DropDownList"
$null = $cmbTune.Items.Add("2 = rotating")
$null = $cmbTune.Items.Add("1 = static (no turn)")
$cmbTune.SelectedIndex = 0

$btnConfirm = New-Ctl Button "1. Confirm parameters" 10 532 220 40 11
$btnLoad = New-Ctl Button "2. Load into drive" 240 532 220 40 11
$btnTune = New-Ctl Button "3. Autotune" 10 578 450 40 11
$lblMsg = New-Ctl Label "select the fan size first." 10 624 450 62 10

# --- middle column: live data
$lblState = New-Ctl Label "Not connected" 470 8 290 30 15
$lblHz = New-Ctl Label "--.- Hz" 470 40 290 58 30
$gridLive = New-Grid 470 100 290 400
$null = $gridLive.Columns.Add("n", "Live data")
$null = $gridLive.Columns.Add("v", "Value")
$gridLive.ReadOnly = $true
$gridLive.Columns[0].FillWeight = 140
$LiveNames = "Speed (RPM)", "Set frequency (Hz)", "Output current (A)", "Output voltage (V)", "Output power (kW)", "DC bus (V)",
    "Output torque (Nm)", "Id (M-axis current, A)", "Iq (T-axis current, A)", "Feedback speed (Hz)", "Power factor angle",
    "Motor temperature (C)", "IGBT temperature (C)", "Switching freq (kHz)", "Back EMF coefficient (V)",
    "Stator resistance (ohm)", "D-axis inductance (mH)", "Q-axis inductance (mH)", "Fault"
foreach ($n in $LiveNames) { $null = $gridLive.Rows.Add($n, "--") }

# STOP is always visible; RUN and speed buttons appear after a good autotune
$btnRun = New-Ctl Button "RUN" 470 508 140 70 16
$btnRun.BackColor = [System.Drawing.Color]::Green
$btnRun.ForeColor = [System.Drawing.Color]::White
$btnStop = New-Ctl Button "STOP" 620 508 140 70 16
$btnStop.BackColor = [System.Drawing.Color]::Red
$btnStop.ForeColor = [System.Drawing.Color]::White
$speedButtons = @()
$i = 0
foreach ($pc in 20, 30, 50, 100) {
    $b = New-Ctl Button "$pc %" (470 + $i * 73) 586 70 44 11
    $b.Tag = $pc
    $speedButtons += $b
    $i++
}
$lblTarget = New-Ctl Label "" 470 636 290 24 10
$btnReset = New-Ctl Button "Fault reset" 470 662 110 26 9

# --- right column: graph and report
$null = New-Ctl Label "Current (red) and Speed (blue)" 772 10 390 24 11
$graph = New-Ctl PictureBox "" 772 38 398 340 9
$graph.BackColor = [System.Drawing.Color]::White
$graph.BorderStyle = "FixedSingle"
$null = New-Ctl Label "Test results at each speed" 772 388 390 22 11
$rec = New-Grid 772 414 398 170
$rec.ReadOnly = $true
foreach ($h in "Speed", "Hz", "RPM", "A", "V", "kW", "Id", "Iq") { $null = $rec.Columns.Add($h, $h) }
$btnPdf = New-Ctl Button "Save PDF + data" 772 592 195 40 11
$btnPrint = New-Ctl Button "Print report" 975 592 195 40 11

# ---------------- behaviour ----------------
function Show-Msg($text) { $lblMsg.Text = $text; $lblMsg.Refresh() }

function Set-Step([int]$s) {
    $script:step = $s
    $btnConfirm.Enabled = ($null -ne $script:model)
    $btnLoad.Enabled = ($s -ge 2)
    $btnTune.Enabled = ($s -ge 3)
    $btnRun.Enabled = ($s -ge 4)
    if ($s -ge 4) { $btnRun.BackColor = [System.Drawing.Color]::Green } else { $btnRun.BackColor = [System.Drawing.Color]::Gray }
    if ($s -lt 4) { $lblTarget.Text = "RUN unlocks after autotune passes" }
    foreach ($b in $speedButtons) { $b.Enabled = ($s -ge 4) }
}

function Test-Connected {
    if ($script:port -and $script:port.IsOpen) { return $true }
    Show-Msg "Press Connect first."
    return $false
}

function Start-Buzzer {
    for ($i = 0; $i -lt 6; $i++) {
        try { [Console]::Beep(2200, 350) } catch {}
        [System.Media.SystemSounds]::Hand.Play()
        Start-Sleep -Milliseconds 200
    }
}

function Stop-Drive {
    for ($i = 0; $i -lt 3; $i++) {
        try { Write-Reg 2 6; return $true } catch { Show-Msg $_.Exception.Message }
    }
    return $false
}

function Get-Value([string]$code) {
    for ($i = 0; $i -lt $ParamDefs.Count; $i++) {
        if ($ParamDefs[$i].code -eq $code) {
            $text = ([string]$grid.Rows[$i].Cells[2].Value).Trim()
            $num = 0.0
            if (-not [double]::TryParse($text, [System.Globalization.NumberStyles]::Float, $inv, [ref]$num)) { throw "$code : '$text' is not a number" }
            if ($num -lt 0) { throw "$code cannot be negative" }
            return $num
        }
    }
}

function Set-Percent([int]$pc) {
    $script:pct = $pc
    $rated = Get-Value "F8.03"
    $max = Get-Value "F0.09"
    $hz = $rated * $pc / 100
    $lblTarget.Text = "Selected: $pc % = {0:N2} Hz ({1:N0} RPM)" -f $hz, ((Get-Value "F8.04") * $pc / 100)
    Write-Reg 1 ([int][Math]::Min(10000, [Math]::Round($hz / $max * 10000)))
}

function Select-Model($name) {
    if ($script:tune) { Show-Msg "Autotune is running. Press STOP first."; return }
    if ($script:sample -and $script:sample.state -ne 3) { Show-Msg "Stop the motor before changing fan size."; return }
    $script:model = $name
    $m = $Models[$name]
    for ($i = 0; $i -lt $ParamDefs.Count; $i++) {
        $d = $ParamDefs[$i]
        if ($d.key) { $val = $m[$d.key] } else { $val = $d.fixed }
        $grid.Rows[$i].Cells[2].Value = ([double]$val).ToString($inv)
        $grid.Rows[$i].Cells[3].Value = ""
        $grid.Rows[$i].DefaultCellStyle.BackColor = [System.Drawing.Color]::White
    }
    foreach ($b in $modelButtons) { if ($b.Tag -eq $name) { $b.BackColor = [System.Drawing.Color]::Gold } else { $b.BackColor = [System.Drawing.SystemColors]::Control } }
    $script:results = @()
    $script:tuneText = "Not done"
    $script:tuned = @{}
    $script:samples.Clear()
    $script:records.Clear()
    $rec.Rows.Clear()
    $graph.Invalidate()
    Set-Step 1
    Show-Msg "$name selected. Check the values (you can edit 'Set value'), then press 1."
}

function Draw-Graph($g, [single]$x, [single]$y, [single]$w, [single]$h) {
    $font = New-Object System.Drawing.Font("Segoe UI", 8)
    $black = [System.Drawing.Brushes]::Black
    $red = New-Object System.Drawing.Pen([System.Drawing.Color]::Red, 2)
    $blue = New-Object System.Drawing.Pen([System.Drawing.Color]::Blue, 2)
    $left = $x + 36; $top = $y + 22; $pw = $w - 76; $ph = $h - 58
    $maxA = 1.0; $maxRpm = 10.0
    if ($script:model) { $maxA = $Models[$script:model].amp; $maxRpm = $Models[$script:model].rpm }
    foreach ($s in $script:samples) {
        if ($s.amp -gt $maxA) { $maxA = $s.amp }
        if ($s.rpm -gt $maxRpm) { $maxRpm = $s.rpm }
    }
    $maxA = [Math]::Ceiling($maxA * 1.2); $maxRpm = [Math]::Ceiling($maxRpm * 1.1)
    for ($i = 0; $i -le 5; $i++) {
        $gy = [single]($top + $ph - $ph * $i / 5)
        $g.DrawLine([System.Drawing.Pens]::LightGray, [single]$left, $gy, [single]($left + $pw), $gy)
        $g.DrawString(("{0:N1}" -f ($maxA * $i / 5)), $font, [System.Drawing.Brushes]::Red, [single]($x + 4), [single]($gy - 7))
        $g.DrawString(("{0:N0}" -f ($maxRpm * $i / 5)), $font, [System.Drawing.Brushes]::Blue, [single]($left + $pw + 4), [single]($gy - 7))
    }
    $g.DrawRectangle([System.Drawing.Pens]::Black, [single]$left, [single]$top, [single]$pw, [single]$ph)
    $g.DrawString("Current (A)", $font, [System.Drawing.Brushes]::Red, [single]($x + 4), [single]($y + 3))
    $g.DrawString("Speed (RPM)", $font, [System.Drawing.Brushes]::Blue, [single]($x + $w - 78), [single]($y + 3))
    $g.DrawString("Time", $font, $black, [single]($left + $pw / 2 - 12), [single]($top + $ph + 18))
    $n = $script:samples.Count
    if ($n -gt 0) {
        $g.DrawString($script:samples[0].time, $font, $black, [single]$left, [single]($top + $ph + 3))
        $g.DrawString($script:samples[$n - 1].time, $font, $black, [single]($left + $pw - 46), [single]($top + $ph + 3))
    }
    $pa = $null; $pr = $null
    for ($i = 0; $i -lt $n; $i++) {
        $s = $script:samples[$i]
        $px = [single]($left + $pw * $i / [Math]::Max(1, $n - 1))
        $ya = [single]($top + $ph - $ph * $s.amp / $maxA)
        $yr = [single]($top + $ph - $ph * $s.rpm / $maxRpm)
        if ($null -ne $pa) {
            $g.DrawLine($red, [single]$pa[0], [single]$pa[1], $px, $ya)
            $g.DrawLine($blue, [single]$pr[0], [single]$pr[1], $px, $yr)
        }
        $pa = @($px, $ya); $pr = @($px, $yr)
    }
    $red.Dispose(); $blue.Dispose(); $font.Dispose()
}
$graph.Add_Paint({ param($sender, $e) Draw-Graph $e.Graphics 0 0 ($sender.ClientSize.Width) ($sender.ClientSize.Height) })

foreach ($b in $modelButtons) { $b.Add_Click({ Select-Model $this.Tag }) }

$grid.Add_CellValueChanged({
    param($sender, $e)
    if ($e.ColumnIndex -eq 2 -and $script:step -gt 1 -and -not $script:tune) {
        if ($script:sample -and $script:sample.state -ne 3) { Show-Msg "Changes apply only after motor is stopped and loaded again." }
        else { Show-Msg "A value was changed. Confirm and load again." }
        $script:tuneText = "Not done"
        Set-Step 1
    }
})

$btnConnect.Add_Click({
    try {
        if ($script:port -and $script:port.IsOpen) {
            if ($script:sample -and $script:sample.state -ne 3) { $null = Stop-Drive }
            $timer.Stop()
            $script:port.Close()
            $script:sample = $null
            $script:tune = $null
            $btnConnect.Text = "Connect"
            $lblState.Text = "Not connected"
            $lblHz.Text = "--.- Hz"
            $script:tuneText = "Not done"
            if ($script:step -gt 1) { Set-Step 1 }
            return
        }
        $script:port = New-Object System.IO.Ports.SerialPort($cmbPort.SelectedItem, 9600, "None", 8, "One")
        $script:port.ReadTimeout = 300
        $script:port.WriteTimeout = 300
        $script:port.Open()
        $btnConnect.Text = "Disconnect"
        Show-Msg "Port open."
        $timer.Start()
    } catch {
        Show-Msg ("Cannot open port. Close QModMaster first. " + $_.Exception.Message)
    }
})

$btnConfirm.Add_Click({
    if ($script:tune) { return }
    try {
        foreach ($d in $ParamDefs) { $null = Get-Value $d.code }
        if (@(0, 1) -notcontains (Get-Value "F0.14")) { throw "F0.14 must be 0 or 1" }
        if ((Get-Value "F8.03") -le 0 -or (Get-Value "F8.03") -gt (Get-Value "F0.09")) { throw "Rated frequency must be above 0 and not above the upper limit" }
        $null = $grid.EndEdit()
        Set-Step 2
        Show-Msg "Parameters confirmed. Press 2 to load them into the drive."
    } catch { Show-Msg $_.Exception.Message }
})

$btnLoad.Add_Click({
    if (-not (Test-Connected) -or $script:tune) { return }
    $text = "Load $($script:model) parameters into the drive?"
    if ($chkReset.Checked) { $text += "`n`nFACTORY RESET is ticked: all other settings in the drive will be erased." }
    if ([System.Windows.Forms.MessageBox]::Show($text, "Load", "YesNo", "Question", "Button2") -ne "Yes") { return }
    $timer.Stop()
    $form.Cursor = "WaitCursor"
    try {
        $values = @{}
        foreach ($d in $ParamDefs) { $values[$d.code] = Get-Value $d.code }
        Set-Step 2
        $script:results = Invoke-Load $values $chkReset.Checked { param($m) Show-Msg $m }
        $bad = @()
        for ($i = 0; $i -lt $script:results.Count; $i++) {
            $r = $script:results[$i]
            if ($null -ne $r.actual) { $grid.Rows[$i].Cells[3].Value = ([double]$r.actual).ToString($inv) }
            if ($r.ok) { $grid.Rows[$i].DefaultCellStyle.BackColor = [System.Drawing.Color]::Honeydew }
            else { $grid.Rows[$i].DefaultCellStyle.BackColor = [System.Drawing.Color]::MistyRose; $bad += $r.code }
        }
        if ($bad.Count -eq 0) { Set-Step 3; Show-Msg "All parameters loaded and checked. Press 3 to autotune." }
        else { Show-Msg ("NOT loaded correctly: " + ($bad -join ", ") + ". Autotune stays locked.") }
    } catch { Show-Msg $_.Exception.Message }
    $form.Cursor = "Default"
    $timer.Start()
})

function Read-MotorData {
    $a = Read-Reg 0xF805
    $v = Read-Regs 0xF810 3
    return ,[int[]]@($a, $v[0], $v[1], $v[2])
}

function Complete-Tune([string]$result) {
    $keypad = $script:tune.keypad
    $script:tune = $null
    if ($result -eq "ok") {
        try {
            if ($keypad) { Write-Reg (Get-Address "F0.00") 2 }
            Set-Step 4
            Set-Percent 20
            $script:tuneText = "PASSED"
            Show-Msg "Autotune completed. Select speed and press RUN."
            [System.Media.SystemSounds]::Asterisk.Play()
            return
        } catch { $result = "fail: " + $_.Exception.Message }
    }
    $null = Stop-Drive
    try { Write-Reg (Get-Address "F8.07") 0 } catch {}
    $reason = $result -replace "^fail: ", ""
    $script:tuneText = "FAILED - $reason"
    Set-Step 3
    Show-Msg "AUTOTUNE FAILED: $reason"
    Start-Buzzer
    $null = [System.Windows.Forms.MessageBox]::Show("AUTOTUNE FAILED`n`n$reason", "Fault", "OK", "Error")
}

$btnTune.Add_Click({
    if (-not (Test-Connected) -or $script:tune) { return }
    if ($cmbTune.SelectedIndex -eq 0) { $type = 2 } else { $type = 1 }
    $text = "Start autotune (F8.07 = $type)?"
    if ($type -eq 2) { $text += "`n`nTHE FAN WILL TURN. Keep everyone clear." }
    if ([System.Windows.Forms.MessageBox]::Show($text, "Autotune", "YesNo", "Warning", "Button2") -ne "Yes") { return }
    try {
        if ((Read-Reg 0x1001) -ne 0) { throw "Drive has a fault. Press Fault reset first." }
        $before = Read-MotorData
        $keypad = $chkKeypad.Checked
        if ($keypad) { Write-Reg (Get-Address "F0.00") 0 }
        Write-Reg (Get-Address "F8.07") $type
        $limit = 20
        if ($keypad) { $limit = 120 }
        $script:tune = @{ before = $before; ran = $false; changed = $false; idle = 0; start = Get-Date; keypad = $keypad; startLimit = $limit }
        Set-Step 3
        $script:tuneText = "Running"
        if ($keypad) { Show-Msg "Now press RUN on the drive keypad (within 2 minutes)." }
        else { Write-Reg 2 1; Show-Msg "Autotune running... wait. STOP aborts." }
    } catch {
        if ($script:tune) { Complete-Tune ("fail: " + $_.Exception.Message) } else { Show-Msg $_.Exception.Message }
    }
})

$btnRun.Add_Click({
    if (-not (Test-Connected) -or $script:step -lt 4) { return }
    $q = "Start the fan at $($script:pct) % speed? Check that the area is clear."
    if ([System.Windows.Forms.MessageBox]::Show($q, "Confirm RUN", "YesNo", "Warning", "Button2") -ne "Yes") { return }
    try { $script:stopping = $false; Set-Percent $script:pct; Write-Reg 2 1; Show-Msg "RUN sent." } catch { Show-Msg $_.Exception.Message }
})

foreach ($b in $speedButtons) {
    $b.Add_Click({
        if (-not (Test-Connected) -or $script:step -lt 4) { return }
        try { Set-Percent ([int]$this.Tag); Show-Msg "Speed set to $($this.Tag) %." } catch { Show-Msg $_.Exception.Message }
    })
}

$btnStop.Add_Click({
    if (-not (Test-Connected)) { return }
    $script:stopping = $true
    if (-not (Stop-Drive)) {
        $null = [System.Windows.Forms.MessageBox]::Show("STOP did not reach the drive. Press STOP on the keypad or switch off power.", "STOP FAILED", "OK", "Error")
        return
    }
    if ($script:tune) {
        $script:tune = $null
        try { Write-Reg 2 5; Write-Reg (Get-Address "F8.07") 0 } catch {}
        $script:tuneText = "Aborted by operator"
        Show-Msg "Autotune aborted. Load parameters again before the next try."
        Set-Step 2
    } else { Show-Msg "STOP sent." }
})

$btnReset.Add_Click({
    if (-not (Test-Connected)) { return }
    try { Write-Reg 2 7; Show-Msg "Fault reset sent." } catch { Show-Msg $_.Exception.Message }
})

function Add-Record($s) {
    $key = "$($script:pct) %"
    $script:records[$key] = $s
    $row = @($key, $s.hz, $s.rpm, $s.amp, $s.volt, $s.kw, $s.id, $s.iq)
    foreach ($r in $rec.Rows) {
        if ($r.Cells[0].Value -eq $key) { for ($i = 1; $i -lt 8; $i++) { $r.Cells[$i].Value = $row[$i] }; return }
    }
    $null = $rec.Rows.Add($row)
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    try {
        $a = Read-Regs 0x1000 10
        $s = [pscustomobject]@{
            time = (Get-Date).ToString("HH:mm:ss"); percent = $script:pct; state = $a[0]; fault = $a[1]
            setHz = $a[2] / 10; hz = $a[3] / 10; rpm = $a[4]; volt = $a[5]; amp = $a[6] / 10; kw = $a[7] / 10
            dc = $a[8]; torque = (To-Signed $a[9]) / 10
            pfAngle = (Scale (Read-Optional 0x100A) 1)
            motorTemp = (Scale (Read-Optional 0x1019) 1); igbtTemp = (Scale (Read-Optional 0x101A) 1)
            carrier = (Scale (Read-Optional 0x101B) 10)
            id = (Scale (Read-Optional 0x101C) 10); iq = (Scale (Read-Optional 0x101D) 10)
            fbHz = (Scale (Read-Optional 0x101E) 10)
        }
        $script:sample = $s
    } catch {
        $lblState.Text = "NO REPLY FROM DRIVE"
        $lblState.ForeColor = "Red"
        $lblHz.Text = "--.- Hz"
        if ($script:tune -and ((Get-Date) - $script:tune.start).TotalSeconds -gt 600) { $timer.Stop(); Complete-Tune "fail: no reply from drive"; $timer.Start() }
        return
    }

    switch ($s.state) {
        1 { $lblState.Text = "RUNNING FORWARD"; $lblState.ForeColor = "Green" }
        2 { $lblState.Text = "RUNNING REVERSE"; $lblState.ForeColor = "DarkOrange" }
        3 { $lblState.Text = "STOPPED"; $lblState.ForeColor = "Black" }
        default { $lblState.Text = "State $($s.state)"; $lblState.ForeColor = "Black" }
    }
    if ($script:tune) { $lblState.Text = "AUTOTUNE..."; $lblState.ForeColor = "DarkOrange" }
    $lblHz.Text = "{0:N1} Hz" -f $s.hz
    $shown = $s.rpm, $s.setHz, $s.amp, $s.volt, $s.kw, $s.dc, $s.torque, $s.id, $s.iq, $s.fbHz, $s.pfAngle, $s.motorTemp, $s.igbtTemp, $s.carrier
    for ($i = 0; $i -lt $shown.Count; $i++) { $gridLive.Rows[$i].Cells[1].Value = $shown[$i] }
    $gridLive.Rows[18].Cells[1].Value = Get-FaultText $s.fault

    # tuned motor values (read while not running)
    if ($s.state -eq 3) {
        try {
            $m = Read-MotorData
            $script:tuned = [ordered]@{ "Back EMF coefficient (V)" = $m[0] / 10; "Stator resistance (ohm)" = $m[1] / 1000; "D-axis inductance (mH)" = $m[2] / 100; "Q-axis inductance (mH)" = $m[3] / 100 }
            $i = 14
            foreach ($v in $script:tuned.Values) { $gridLive.Rows[$i].Cells[1].Value = $v; $i++ }
        } catch {}
    }

    if ($script:tune) {
        try {
            $f807 = Read-Reg (Get-Address "F8.07")
            $result = Test-Tune $script:tune $s.state $s.fault $f807 (Read-MotorData) ((Get-Date) - $script:tune.start).TotalSeconds
        } catch {
            $result = "busy"
            if ($s.fault -ne 0) { $result = "fail: " + (Get-FaultText $s.fault) }
        }
        if ($result -ne "busy") { $timer.Stop(); Complete-Tune $result; $timer.Start() }
        $script:lastFault = $s.fault
        return
    }

    if ($s.state -eq 3) { $script:stopping = $false }
    if ($script:step -ge 4) {
        try {
            $target = (Get-Value "F8.03") * $script:pct / 100
            if (Test-Record $s.state $script:stopping $s.hz $script:prevHz $target) {
                $null = $script:samples.Add($s)
                $graph.Invalidate()
                # store the result when the speed has reached the selected percentage
                if ([Math]::Abs($s.hz - $target) -le 0.3) { Add-Record $s }
            }
        } catch {}
    }
    $script:prevHz = $s.hz

    if ($s.fault -ne 0 -and $script:lastFault -eq 0) {
        $null = Stop-Drive
        $script:lastFault = $s.fault
        Show-Msg ("DRIVE FAULT: " + (Get-FaultText $s.fault))
        $timer.Stop()
        Start-Buzzer
        $timer.Start()
    }
    $script:lastFault = $s.fault
})

# ---------------- report ----------------
function Get-ReportLines {
    $L = New-Object System.Collections.ArrayList
    $null = $L.Add("HVLS FAN TEST REPORT - DARWIN 900 DRIVE")
    $null = $L.Add("Date: $((Get-Date).ToString('dd-MM-yyyy HH:mm'))    Fan size: $($script:model)    Job / motor no: $($txtJob.Text)")
    $null = $L.Add("Autotune: $($script:tuneText)")
    $null = $L.Add("")
    $null = $L.Add("PARAMETERS")
    $null = $L.Add(("{0,-7} {1,-26} {2,9} {3,9}  {4}" -f "Code", "Name", "Set", "In drive", "Check"))
    for ($i = 0; $i -lt $ParamDefs.Count; $i++) {
        $check = "not loaded"
        if ($script:results.Count -gt $i) { if ($script:results[$i].ok) { $check = "OK" } else { $check = "MISMATCH" } }
        $c = $grid.Rows[$i].Cells
        $null = $L.Add(("{0,-7} {1,-26} {2,9} {3,9}  {4}" -f $c[0].Value, $c[1].Value, $c[2].Value, $c[3].Value, $check))
    }
    $null = $L.Add("")
    $null = $L.Add("MOTOR DATA FROM DRIVE")
    foreach ($k in $script:tuned.Keys) { $null = $L.Add(("{0,-28} {1}" -f $k, $script:tuned[$k])) }
    $null = $L.Add("")
    $null = $L.Add("RESULTS AT EACH SPEED")
    $fmt = "{0,-6} {1,6} {2,5} {3,5} {4,4} {5,4} {6,6} {7,6} {8,5} {9,6} {10,5} {11,5}"
    $null = $L.Add(($fmt -f "Speed", "Hz", "RPM", "A", "V", "kW", "Id", "Iq", "DCbus", "Torque", "MotC", "IGBTC"))
    foreach ($k in $script:records.Keys) {
        $s = $script:records[$k]
        $null = $L.Add(($fmt -f $k, $s.hz, $s.rpm, $s.amp, $s.volt, $s.kw, $s.id, $s.iq, $s.dc, $s.torque, $s.motorTemp, $s.igbtTemp))
    }
    $missing = @("20 %", "30 %", "50 %", "100 %" | Where-Object { -not $script:records.Contains($_) })
    if ($missing.Count) { $null = $L.Add("Not tested: " + ($missing -join ", ")) }
    $null = $L.Add("")
    $null = $L.Add("Tested by: ____________________      Signature: ____________________")
    return ,$L
}

function New-ReportDocument {
    $script:page = 1
    $doc = New-Object System.Drawing.Printing.PrintDocument
    $doc.DocumentName = "Fan test $($script:model)"
    $doc.Add_BeginPrint({ $script:page = 1 })
    $doc.Add_PrintPage({
        param($sender, $e)
        $g = $e.Graphics
        $area = $e.MarginBounds
        if ($script:page -eq 1) {
            $font = New-Object System.Drawing.Font("Consolas", 9)
            $y = [single]$area.Top
            foreach ($line in (Get-ReportLines)) {
                $g.DrawString($line, $font, [System.Drawing.Brushes]::Black, [single]($area.Left - 40), $y)
                $y += 15
            }
            $font.Dispose()
            $script:page = 2
            $e.HasMorePages = $true
        } else {
            Draw-Graph $g $area.Left $area.Top $area.Width 420
            $font = New-Object System.Drawing.Font("Consolas", 8)
            $y = [single]($area.Top + 450)
            $g.DrawString("Time      Set%     Hz     A     V    kW     Id     Iq", $font, [System.Drawing.Brushes]::Black, [single]$area.Left, $y)
            $count = $script:samples.Count
            $skip = [Math]::Max(1, [Math]::Ceiling($count / 30))
            for ($i = 0; $i -lt $count; $i += $skip) {
                $s = $script:samples[$i]
                $y += 13
                $g.DrawString(("{0,-9} {1,4} {2,6} {3,5} {4,5} {5,5} {6,6} {7,6}" -f $s.time, $s.percent, $s.hz, $s.amp, $s.volt, $s.kw, $s.id, $s.iq), $font, [System.Drawing.Brushes]::Black, [single]$area.Left, $y)
            }
            $font.Dispose()
            $e.HasMorePages = $false
        }
    })
    return $doc
}

$btnPdf.Add_Click({
    if (-not $script:model) { Show-Msg "Select a fan size first."; return }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = "PDF file (*.pdf)|*.pdf"
    $dlg.FileName = "FanTest_$($script:model -replace ' ', '')_$((Get-Date).ToString('yyyyMMdd_HHmm')).pdf"
    if ($dlg.ShowDialog() -ne "OK") { return }
    try {
        # all samples go to a CSV file next to the PDF
        $csv = [System.IO.Path]::ChangeExtension($dlg.FileName, ".csv")
        if ($script:samples.Count) { $script:samples.ToArray() | Export-Csv -LiteralPath $csv -NoTypeInformation }
        $doc = New-ReportDocument
        $doc.PrinterSettings.PrinterName = "Microsoft Print to PDF"
        if (-not $doc.PrinterSettings.IsValid) { throw "'Microsoft Print to PDF' printer is not installed on this PC." }
        $doc.PrinterSettings.PrintToFile = $true
        $doc.PrinterSettings.PrintFileName = $dlg.FileName
        $doc.Print()
        Show-Msg "Saved: $($dlg.FileName)"
    } catch { Show-Msg $_.Exception.Message }
})

$btnPrint.Add_Click({
    if (-not $script:model) { Show-Msg "Select a fan size first."; return }
    try {
        $doc = New-ReportDocument
        $dlg = New-Object System.Windows.Forms.PrintDialog
        $dlg.Document = $doc
        $dlg.UseEXDialog = $true
        if ($dlg.ShowDialog() -eq "OK") { $doc.Print() }
    } catch { Show-Msg $_.Exception.Message }
})

$form.Add_FormClosing({
    $timer.Stop()
    if ($script:port -and $script:port.IsOpen) {
        if (-not (Stop-Drive)) { $null = [System.Windows.Forms.MessageBox]::Show("Could not send STOP. Check the drive now.", "Warning", "OK", "Warning") }
        if ($script:tune) { try { Write-Reg (Get-Address "F8.07") 0 } catch {} }
        $script:port.Close()
    }
})

# shrink everything on small screens so that all buttons are visible
$area = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$k = [Math]::Min(1.0, [Math]::Min(($area.Width - 20) / 1180, ($area.Height - 45) / 695))
if ($k -lt 1) {
    foreach ($c in $form.Controls) {
        $c.SetBounds([int]($c.Left * $k), [int]($c.Top * $k), [int]($c.Width * $k), [int]($c.Height * $k))
        $c.Font = New-Object System.Drawing.Font("Segoe UI", [single]($c.Font.Size * $k))
    }
}

Set-Step 1
$null = $form.ShowDialog()
