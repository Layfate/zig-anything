# Sample functions, the same in every language under tests/langs.

# ASCII letters and digits in lower case; everything else becomes one dash.
function ConvertTo-Slug {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    ($Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
}

function mean([double[]]$Values) {
    if ($Values.Count -eq 0) { throw 'no values' }
    $sum = 0.0
    foreach ($x in $Values) { $sum += $x }
    return $sum / $Values.Count
}

# Untyped on purpose: a [double[]] parameter would receive a copy.
function scale($Values, [double]$By) {
    for ($i = 0; $i -lt $Values.Count; $i++) { $Values[$i] = $Values[$i] * $By }
}

function Get-Longest([string[]]$Words, [switch]$Upper) {
    Write-Host 'longest'
    $best = $null
    foreach ($w in $Words) { if ($null -eq $best -or $w.Length -gt $best.Length) { $best = $w } }
    if ($Upper) { $best = "$best".ToUpperInvariant() }
    $best
}

function Get-Evens {
    [OutputType([int[]])]
    param([int[]]$Numbers)
    $Numbers | Where-Object { $_ % 2 -eq 0 }
}

function Get-Info([int]$Id) {
    if ($Id -eq 0) { exit 4 }
    [pscustomobject]@{ Id = $Id; Date = '2024-01-02T03:04:05'; Tags = @('a', 'b') }
}
