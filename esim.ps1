<#
.SYNOPSIS
Manage eSIM profiles on a Quectel modem over its AT port.
.EXAMPLE
esim.ps1 list
esim.ps1 switch 2
#>
param(
    [ValidateSet('list','switch','eid','port','selftest')]
    [string]$Action = 'list',
    [int]$Profile,
    [string]$Port
)

function Find-AtPort {
    $d = Get-PnpDevice -Class Ports -Status OK -ErrorAction SilentlyContinue |
         Where-Object FriendlyName -match 'Quectel USB AT Port \(COM(\d+)\)'
    if (-not $d) { throw 'Quectel AT port not found - is the modem plugged in?' }
    if ($d.Count -gt 1) { Write-Warning "Several modems found, using the first: $($d[0].FriendlyName)" }
    [regex]::Match(@($d)[0].FriendlyName, 'COM\d+').Value
}

function Invoke-At {
    param([string]$ComPort, [string[]]$Commands)

    $sp = New-Object System.IO.Ports.SerialPort $ComPort,115200,'None',8,'One'
    $sp.ReadTimeout = 5000
    $sp.NewLine = "`r"
    $sp.Open()
    try {
        foreach ($c in $Commands) {
            $sp.DiscardInBuffer()
            $sp.WriteLine($c)
            $buf = ''
            $deadline = [datetime]::UtcNow.AddSeconds(8)
            while ([datetime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 150
                $buf += $sp.ReadExisting()
                if ($buf -match '(?m)^(OK|ERROR|\+CME ERROR.*)\s*$') { break }
            }
            $buf
        }
    } finally { $sp.Close() }
}

# Parsing lives in its own function so selftest can exercise it without hardware.
function Parse-ProfileDetail {
    param([string]$Response, [int]$Id)

    $m = [regex]::Match($Response, '\+QESIM:\s*"profile_detail",([^,]*),(\d),"([^"]*)","([^"]*)","([^"]*)",(\d)')
    if (-not $m.Success) { return $null }
    [pscustomobject]@{
        Id       = $Id
        Active   = ($m.Groups[2].Value -eq '1')
        Nickname = $m.Groups[3].Value
        Provider = $m.Groups[4].Value
        ICCID    = $m.Groups[1].Value
    }
}

if ($Action -eq 'selftest') {
    $fixture = '+QESIM: "profile_detail",89000000000000000001,1,"ExampleProfile","ExampleOp","ExampleOp",2' + "`r`nOK"
    $p = Parse-ProfileDetail -Response $fixture -Id 2
    if (-not $p)                            { throw 'selftest: line did not parse' }
    if ($p.ICCID -ne '89000000000000000001'){ throw "selftest: ICCID = $($p.ICCID)" }
    if (-not $p.Active)                     { throw 'selftest: Active must be true when state=1' }
    if ($p.Nickname -ne 'ExampleProfile')       { throw "selftest: Nickname = $($p.Nickname)" }
    if (Parse-ProfileDetail -Response 'ERROR' -Id 1) { throw 'selftest: ERROR must not parse' }
    'selftest OK'
    return
}

if (-not $Port) { $Port = Find-AtPort }

switch ($Action) {
    'port' { $Port }

    'eid' {
        $r = Invoke-At -ComPort $Port -Commands 'AT+QESIM="eid"'
        $m = [regex]::Match($r, '"eid",(\w+)')
        if ($m.Success) { $m.Groups[1].Value } else { 'No EID - either no eUICC in the slot, or LPA is disabled' }
    }

    'list' {
        $cmds = 1..8 | ForEach-Object { "AT+QESIM=`"profile_detail`",$_" }
        $responses = Invoke-At -ComPort $Port -Commands $cmds
        $found = for ($i = 0; $i -lt $responses.Count; $i++) {
            Parse-ProfileDetail -Response $responses[$i] -Id ($i + 1)
        }
        if (-not $found) { "No profiles (or no eUICC inserted). Port: $Port"; return }
        $found | Format-Table -AutoSize @{n='#';e={$_.Id}},
                                       @{n='';e={if ($_.Active) {'>'} else {' '}}},
                                       Nickname, Provider, ICCID
    }

    'switch' {
        if (-not $Profile) { throw 'Specify a profile number: esim.ps1 switch 2' }
        Write-Host "Switching to profile $Profile - the link will drop for ~30 s..." -ForegroundColor Yellow
        $r = Invoke-At -ComPort $Port -Commands "AT+QESIM=`"enable_profile`",$Profile"
        if ($r -match 'OK') { "Profile $Profile is now active" } else { "Failed: $r" }
    }
}
