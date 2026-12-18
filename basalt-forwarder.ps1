# Forward to the repo-owned launcher in <repo>\tools\basalt\basalt.ps1.
$Repo = if ($env:BASALT_REPO) { $env:BASALT_REPO } else { Join-Path $env:USERPROFILE 'Documents\GitHub\Basalt-Ampere' }
$Repo = [System.IO.Path]::GetFullPath($Repo)
$Launcher = Join-Path $Repo 'tools\basalt\basalt.ps1'
if (-not (Test-Path -LiteralPath $Launcher -PathType Leaf)) {
    [Console]::Error.WriteLine("Basalt launcher not found at $Launcher (set BASALT_REPO to the repo root).")
    exit 2
}
& $Launcher @args
exit $LASTEXITCODE
