# ZigAnything recorder for PowerShell sources (Windows PowerShell 5.1, PowerShell 7+).
# usage: record.ps1 <run|bench> <source> <function> <cases.jsonl> <out> [iterations]
# The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
# Keep this file ASCII: Windows PowerShell reads scripts without a BOM as ANSI.
$za = @{ Mode = $args[0]; Source = $args[1]; Function = $args[2]; Cases = $args[3]; Out = $args[4]; Iterations = [int]$args[5] }

function ZaFail([string]$Message) {
    [Console]::Error.WriteLine("zig-anything recorder: $Message")
    [Environment]::Exit(86)
}

# JSON is read by the platform's parser and turned into the values a script
# would use: int or long, double, string, bool, arrays and hashtables.
# ConvertFrom-Json is avoided because it turns date-like strings into dates
# (7) and fractions into decimals (5.1).
if ($PSVersionTable.PSVersion.Major -ge 6) {
    function ZaParse([string]$Text) { , (ZaFromElement ([System.Text.Json.JsonDocument]::Parse($Text).RootElement)) }
    function ZaFromElement($e) {
        switch ($e.ValueKind.ToString()) {
            'Object' {
                $h = @{}
                foreach ($p in $e.EnumerateObject()) { $h[$p.Name] = ZaFromElement $p.Value }
                if ($h.Count -eq 1 -and $h.ContainsKey('$num')) { return (ZaNum $h['$num']) }
                return $h
            }
            'Array' {
                $list = New-Object System.Collections.ArrayList
                foreach ($x in $e.EnumerateArray()) { [void]$list.Add((ZaFromElement $x)) }
                return , $list.ToArray()
            }
            'String' { return $e.GetString() }
            'Number' {
                $i = 0; $l = [long]0
                if ($e.TryGetInt32([ref]$i)) { return $i }
                if ($e.TryGetInt64([ref]$l)) { return $l }
                return $e.GetDouble()
            }
            'True' { return $true }
            'False' { return $false }
        }
        return $null
    }
} else {
    Add-Type -AssemblyName System.Web.Extensions
    $zaJson = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $zaJson.MaxJsonLength = [int]::MaxValue
    function ZaParse([string]$Text) { , (ZaFromObject $zaJson.DeserializeObject($Text)) }
    function ZaFromObject($v) {
        if ($v -is [decimal]) { return [double]$v }
        if ($v -is [System.Collections.IDictionary]) {
            if ($v.Count -eq 1 -and $v.ContainsKey('$num')) { return (ZaNum $v['$num']) }
            $h = @{}
            foreach ($k in $v.Keys) { $h[$k] = ZaFromObject $v[$k] }
            return $h
        }
        if ($v -is [array]) {
            $out = New-Object object[] $v.Length
            for ($i = 0; $i -lt $v.Length; $i++) { $out[$i] = ZaFromObject $v[$i] }
            return , $out
        }
        return $v
    }
}

function ZaNum([string]$Tag) {
    if ($Tag -eq 'NaN') { return [double]::NaN }
    if ($Tag -eq 'Infinity') { return [double]::PositiveInfinity }
    return [double]::NegativeInfinity
}

function ZaString([string]$s) {
    $b = New-Object System.Text.StringBuilder
    [void]$b.Append('"')
    foreach ($c in $s.ToCharArray()) {
        $n = [int]$c
        if ($n -eq 34) { [void]$b.Append('\"') }
        elseif ($n -eq 92) { [void]$b.Append('\\') }
        elseif ($n -lt 32) { [void]$b.Append('\u' + $n.ToString('x4')) }
        else { [void]$b.Append($c) }
    }
    [void]$b.Append('"')
    return $b.ToString()
}

# A string holding half of a surrogate pair is not Unicode text: its bytes
# (WTF-8) are recorded instead.
function ZaText([string]$s) {
    $lone = $false
    for ($i = 0; $i -lt $s.Length; $i++) {
        if ([char]::IsHighSurrogate($s[$i]) -and $i + 1 -lt $s.Length -and [char]::IsLowSurrogate($s[$i + 1])) { $i++ }
        elseif ([char]::IsSurrogate($s[$i])) { $lone = $true; break }
    }
    if (-not $lone) { return (ZaString $s) }
    $bytes = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $s.Length; $i++) {
        $n = [int]$s[$i]
        if ([char]::IsHighSurrogate($s[$i]) -and $i + 1 -lt $s.Length -and [char]::IsLowSurrogate($s[$i + 1])) {
            foreach ($x in [Text.Encoding]::UTF8.GetBytes($s.Substring($i, 2))) { [void]$bytes.Add([int]$x) }
            $i++
        } elseif ([char]::IsSurrogate($s[$i])) {
            [void]$bytes.Add(0xE0 -bor ($n -shr 12)); [void]$bytes.Add(0x80 -bor (($n -shr 6) -band 63)); [void]$bytes.Add(0x80 -bor ($n -band 63))
        } else {
            foreach ($x in [Text.Encoding]::UTF8.GetBytes([string]$s[$i])) { [void]$bytes.Add([int]$x) }
        }
    }
    return '{"$bytes":[' + ($bytes -join ',') + ']}'
}

function ZaEncode($v, [int]$Depth = 0) {
    if ($Depth -gt 60) { return '{"$opaque":"depth"}' }
    if ($null -eq $v -or $v -is [DBNull]) { return 'null' }
    if ($v -is [psobject] -and $null -ne $v.PSObject.BaseObject -and $v.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) { $v = $v.PSObject.BaseObject }
    if ($v -is [bool] -or $v -is [switch]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [string] -or $v -is [char]) { return (ZaText ([string]$v)) }
    if ($v -is [double] -or $v -is [single]) {
        $d = [double]$v
        if ([double]::IsNaN($d)) { return '{"$num":"NaN"}' }
        if ([double]::IsPositiveInfinity($d)) { return '{"$num":"Infinity"}' }
        if ([double]::IsNegativeInfinity($d)) { return '{"$num":"-Infinity"}' }
        return $d.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($v -is [enum]) { return (ZaText $v.ToString()) }
    if ($v -is [ValueType] -and $v -is [IFormattable] -and $v -isnot [datetime] -and $v -isnot [guid] -and $v -isnot [timespan]) {
        return $v.ToString($null, [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($v -is [ValueType] -and $v -isnot [System.Collections.IEnumerable]) { return (ZaText $v.ToString()) }
    if ($v -is [scriptblock] -or $v -is [type]) { return '{"$opaque":"' + $v.GetType().Name + '"}' }
    $parts = New-Object System.Collections.ArrayList
    if ($v -is [System.Collections.IDictionary]) {
        foreach ($k in $v.Keys) { [void]$parts.Add((ZaText ([string]$k)) + ':' + (ZaEncode $v[$k] ($Depth + 1))) }
        return '{' + ($parts -join ',') + '}'
    }
    if ($v -is [System.Collections.IEnumerable]) {
        foreach ($x in $v) { [void]$parts.Add((ZaEncode $x ($Depth + 1))) }
        return '[' + ($parts -join ',') + ']'
    }
    foreach ($p in $v.PSObject.Properties) { [void]$parts.Add((ZaText $p.Name) + ':' + (ZaEncode $p.Value ($Depth + 1))) }
    return '{' + ($parts -join ',') + '}'
}

# What the function wrote to the pipeline. PowerShell gives callers nothing,
# one value, or an array; a function that declares an array result with
# [OutputType([x[]])] is recorded as an array whatever its length.
function ZaResult($Items, [bool]$AlwaysArray) {
    if ($AlwaysArray) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($x in $Items) { [void]$parts.Add((ZaEncode $x)) }
        return '[' + ($parts -join ',') + ']'
    }
    if ($Items.Count -eq 0) { return 'null' }
    if ($Items.Count -eq 1) { return (ZaEncode $Items[0]) }
    return (ZaEncode $Items)
}

$za.Lines = [IO.File]::ReadAllLines($za.Cases, [Text.Encoding]::UTF8) | Where-Object { $_.Trim() }
$za.Raw = New-Object System.Collections.ArrayList
foreach ($zaLine in $za.Lines) { [void]$za.Raw.Add((ZaParse $zaLine)['args']) }
Set-Location -LiteralPath (Split-Path -Parent $za.Source)
try {
    if ($za.Source -like '*.psm1') {
        # Dot-source the module's text, so functions it does not export resolve too.
        . ([scriptblock]::Create([IO.File]::ReadAllText($za.Source))) | Out-Null
    } else { . $za.Source | Out-Null }
} catch { ZaFail "cannot load $($za.Source): $($_.Exception.Message)" }
$za.Command = Get-Command -Name $za.Function -CommandType Function -ErrorAction SilentlyContinue
if (-not $za.Command) { ZaFail "'$($za.Function)' is not a function in $($za.Source)" }
$zaAst = $za.Command.ScriptBlock.Ast
$zaParams = $zaAst.Parameters
if (-not $zaParams -and $zaAst.Body.ParamBlock) { $zaParams = $zaAst.Body.ParamBlock.Parameters }
$za.Names = @($zaParams | Where-Object { $_ } | ForEach-Object { $_.Name.VariablePath.UserPath })
$za.Array = [bool]($za.Command.OutputType | Where-Object { $_.Name -like '*`[`]' })

# Arguments are passed by name, so switches work too.
function ZaSplat($CaseArgs) {
    $h = @{}
    for ($i = 0; $i -lt $CaseArgs.Count; $i++) { $h[$za.Names[$i]] = $CaseArgs[$i] }
    return $h
}

if ($za.Mode -eq 'run') {
    $za.First = [int]$env:ZA_START
    try { [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $za.Out) 'runtime.txt'), "powershell $($PSVersionTable.PSVersion)`n") }
    catch { } # a parallel run is writing the same text
    $za.Writer = New-Object IO.StreamWriter($za.Out, ($za.First -gt 0), (New-Object Text.UTF8Encoding($false)))
    $za.Writer.NewLine = "`n"
    for ($zaI = $za.First; $zaI -lt $za.Raw.Count; $zaI++) {
        $zaArgs = $za.Raw[$zaI]
        if ($null -eq $zaArgs) { $zaArgs = @() }
        $zaSplat = ZaSplat $zaArgs
        $zaBefore = if ($env:ZA_EFFECTS -eq '1') { ZaEncode @($zaArgs) } else { '' }
        $zaItems = New-Object System.Collections.ArrayList
        try {
            & $za.Command @zaSplat 2>$null 3>$null 4>$null 5>$null 6>$null | ForEach-Object { [void]$zaItems.Add($_) }
            $zaRec = '{"ok":' + (ZaResult $zaItems $za.Array)
        } catch {
            $zaErr = $_.Exception
            # `throw "text"` arrives as a RuntimeException; .NET errors are wrapped once.
            if ($zaErr -is [System.Management.Automation.MethodInvocationException] -and $zaErr.InnerException) { $zaErr = $zaErr.InnerException }
            $zaMsg = [string]$zaErr.Message
            if ($zaMsg.Length -gt 200) { $zaMsg = $zaMsg.Substring(0, 200) }
            $zaRec = '{"err":' + (ZaString $zaErr.GetType().Name) + ',"msg":' + (ZaText $zaMsg)
        }
        if ($env:ZA_EFFECTS -eq '1') {
            $zaAfter = ZaEncode @($zaArgs)
            if ($zaAfter -cne $zaBefore) { $zaRec += ',"mut":' + $zaAfter }
        }
        $za.Writer.WriteLine($zaRec + '}')
        $za.Writer.Flush()
    }
    $za.Writer.Dispose()
} elseif ($za.Mode -eq 'bench') {
    $zaSplats = @(foreach ($r in $za.Raw) { ZaSplat $r })
    foreach ($s in $zaSplats) { try { $null = & $za.Command @s 2>$null 3>$null 6>$null } catch { } }
    $zaWatch = [Diagnostics.Stopwatch]::StartNew()
    for ($zaI = 0; $zaI -lt $za.Iterations; $zaI++) {
        foreach ($s in $zaSplats) { try { $null = & $za.Command @s 2>$null 3>$null 6>$null } catch { } }
    }
    $zaWatch.Stop()
    $zaNs = [long]($zaWatch.ElapsedTicks * (1e9 / [Diagnostics.Stopwatch]::Frequency))
    [IO.File]::WriteAllText($za.Out, "{`"cases`":$($zaSplats.Count),`"iterations`":$($za.Iterations),`"ns`":$zaNs}`n")
} else { ZaFail "unknown mode '$($za.Mode)'" }
