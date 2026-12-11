[CmdletBinding()]
param(
    [string]$Tag = "",
    [switch]$Continue,
    [switch]$SkipAnalyze,
    [string[]]$ExtraPaths = @()
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot   = Split-Path -Parent $PSScriptRoot
$PatchesDir = Join-Path $RepoRoot "patches"
$CacheDir   = Join-Path $RepoRoot ".upstream-cache"
$StateFile  = Join-Path $CacheDir ".git\aria2-target-tag"
$StagePaths = @("lib", "android/app/build.gradle", "android/app/src/main/AndroidManifest.xml") + @($ExtraPaths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

function Invoke-Git {
    [OutputType([int])]
    param([Parameter(Mandatory)][string[]]$ArgsList, [switch]$AllowFail)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & git @ArgsList | Out-Host
        $rc = [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if (-not $AllowFail -and $rc -ne 0) {
        throw "git $($ArgsList -join ' ') failed with exit code $rc"
    }
    return $rc
}

function Test-PathInScope([string]$RelPath) {
    $normPath = $RelPath.Replace('\', '/')
    foreach ($sp in $StagePaths) {
        $normScope = $sp.Replace('\', '/').TrimEnd('/')
        if ($normPath -eq $normScope -or $normPath.StartsWith("$normScope/")) { return $true }
    }
    return $false
}

function Reset-OutOfScopeIndexEntries([string]$BaseSha) {
    $StagedAll = @(& git -C $CacheDir diff --cached --name-only $BaseSha)
    foreach ($f in $StagedAll) {
        if (-not [string]::IsNullOrWhiteSpace($f) -and -not (Test-PathInScope $f)) {
            Write-Host "Unstaging non-Aria2 path outside ($($StagePaths -join ', ')): $f" -ForegroundColor Yellow
            Invoke-Git @("-C", $CacheDir, "reset", "-q", $BaseSha, "--", $f) -AllowFail | Out-Null
        }
    }
}

function Export-VerifiedPatch([string]$TargetTag) {
    $TagSha = (& git -C $CacheDir rev-parse "refs/tags/$TargetTag^{commit}").Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($TagSha)) {
        throw "Failed to resolve refs/tags/$TargetTag^{commit}."
    }

    # Guard against amending upstream tag commit directly if `git am` was manually aborted
    $ParentSha = (& git -C $CacheDir rev-parse --verify "HEAD~1^{commit}" 2>$null)
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ParentSha) -or $ParentSha.Trim() -ne $TagSha) {
        throw "Safety abort: HEAD~1 does not match target tag $TargetTag ($TagSha). Was 'git am --abort' run manually? Re-run .\scripts\update-patch.ps1 -Tag `"$TargetTag`" to restart cleanly."
    }

    # Ensure no out-of-scope files (pubspec.lock, .vscode/, generated_plugin_registrant.*) are staged before amending
    Reset-OutOfScopeIndexEntries -BaseSha $TagSha

    # 1. Normalize commit subject on aria2-work FIRST (before flutter pub get touches tracked lock/registrant files)
    Invoke-Git @("-C", $CacheDir, "-c", "user.name=WenHe233", "-c", "user.email=WenHe233@users.noreply.github.com",
                 "commit", "--amend", "-m", "feat: aria2 archive push") | Out-Null

    # Assert non-empty Aria2 diff and zero out-of-scope files in the committed tree
    $diffRc = Invoke-Git (@("-C", $CacheDir, "diff", "--quiet", $TagSha, "HEAD", "--") + $StagePaths) -AllowFail
    if ($diffRc -eq 0) {
        throw "Safety abort: Aria2 commit has empty diff against $TargetTag in ($($StagePaths -join ', '))."
    }
    $CommittedFiles = @(& git -C $CacheDir diff --name-only $TagSha HEAD)
    foreach ($cf in $CommittedFiles) {
        if (-not [string]::IsNullOrWhiteSpace($cf) -and -not (Test-PathInScope $cf)) {
            throw "Safety abort: Unexpected non-Aria2 file '$cf' in commit diff."
        }
    }

    # Clean unstaged editor artifacts before running Flutter analyzer
    Invoke-Git @("-C", $CacheDir, "reset", "--hard", "HEAD") | Out-Null
    Invoke-Git @("-C", $CacheDir, "clean", "-fd") | Out-Null

    # 2. Run Flutter semantic compile check
    if (-not $SkipAnalyze) {
        $PubspecPath = Join-Path $CacheDir "pubspec.yaml"
        Push-Location $CacheDir
        try {
            & flutter pub get
            if ($LASTEXITCODE -ne 0) {
                Write-Host "Plain 'flutter pub get' hit local Flutter SDK version skew; retrying with temporary working-tree intl override..." -ForegroundColor Yellow
                $rawPub = [System.IO.File]::ReadAllText($PubspecPath)
                if ($rawPub -match '(?m)^dependency_overrides:\s*$') {
                    $patchedPub = $rawPub -replace '(?m)^dependency_overrides:\s*$', "dependency_overrides:`n  intl: any"
                } else {
                    $patchedPub = $rawPub + "`ndependency_overrides:`n  intl: any`n"
                }
                [System.IO.File]::WriteAllText($PubspecPath, $patchedPub, (New-Object System.Text.UTF8Encoding($false)))
                & flutter pub get
                if ($LASTEXITCODE -ne 0) {
                    throw "flutter pub get failed even with SDK skew override (or pass -SkipAnalyze to defer to CI's exact upstream FLUTTER_VERSION)."
                }
            }
            & flutter analyze --no-fatal-infos --no-fatal-warnings lib
            if ($LASTEXITCODE -ne 0) {
                throw "flutter analyze found Dart compile errors. Fix files in .upstream-cache and re-run .\scripts\update-patch.ps1 -Continue"
            }
        } finally {
            Pop-Location
            Invoke-Git @("-C", $CacheDir, "checkout", "-q", "HEAD", "--", "pubspec.yaml", "pubspec.lock") -AllowFail | Out-Null
        }
        # 3. Wipe `flutter pub get` mutations to tracked generated_plugin_registrant.*
        Invoke-Git @("-C", $CacheDir, "reset", "--hard", "HEAD") | Out-Null
        Invoke-Git @("-C", $CacheDir, "clean", "-fd") | Out-Null
    }

    # 4. Native Git C file export (UTF-8 without BOM + LF; NEVER PowerShell stdout `>`)
    $TmpDir = Join-Path $RepoRoot "patches\.tmp-export"
    if (Test-Path $TmpDir) { Remove-Item $TmpDir -Recurse -Force }
    New-Item -ItemType Directory -Path $TmpDir | Out-Null

    Invoke-Git @("-C", $CacheDir, "format-patch", "--full-index", "--no-signature", "-1", "-o", $TmpDir) | Out-Null
    $Generated = @(Get-ChildItem -Path $TmpDir -Filter "*.patch")
    if ($Generated.Count -ne 1) { throw "Expected 1 generated patch, found $($Generated.Count)" }

    # 5. Round-trip self-test onto clean checkout of refs/tags/$TargetTag before overwriting patches/*.patch
    Invoke-Git @("-C", $CacheDir, "checkout", "-f", "-B", "aria2-verify", "refs/tags/$TargetTag") | Out-Null
    Invoke-Git @("-C", $CacheDir, "clean", "-fd") | Out-Null
    Invoke-Git @("-C", $CacheDir, "-c", "user.name=verify", "-c", "user.email=verify@local",
                 "am", "--3way", $Generated[0].FullName) | Out-Null

    Get-ChildItem -Path $PatchesDir -Filter "*.patch" -ErrorAction SilentlyContinue | Remove-Item -Force
    Move-Item -Path $Generated[0].FullName -Destination (Join-Path $PatchesDir "0001-feat-aria2-archive-push.patch") -Force
    Remove-Item $TmpDir -Recurse -Force
    Remove-Item $StateFile -Force -ErrorAction SilentlyContinue

    Write-Host "`n[OK] Verified & exported patches/0001-feat-aria2-archive-push.patch for $TargetTag" -ForegroundColor Green
    Write-Host "Next: git add patches/0001-feat-aria2-archive-push.patch ; git commit -m `"chore(patch): update aria2 patch for $TargetTag`" ; git push"
}

if (-not $Continue) {
    $PatchFiles = @(Get-ChildItem -Path $PatchesDir -Filter "*.patch" -ErrorAction SilentlyContinue)
    if ($PatchFiles.Count -ne 1) { throw "Expected exactly 1 .patch file in $PatchesDir, found $($PatchFiles.Count)." }

    if ([string]::IsNullOrWhiteSpace($Tag)) {
        $Tag = (& gh api "repos/jiangtian616/JHenTai/releases/latest" --jq ".tag_name").Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($Tag)) { throw "Failed to query upstream latest release tag." }
    }

    if (-not (Test-Path (Join-Path $CacheDir ".git"))) {
        Invoke-Git @("clone", "-c", "core.longpaths=true", "-c", "core.autocrlf=input",
                     "https://github.com/jiangtian616/JHenTai.git", $CacheDir) | Out-Null
    }
    Invoke-Git @("-C", $CacheDir, "config", "core.longpaths", "true") | Out-Null
    Invoke-Git @("-C", $CacheDir, "config", "core.autocrlf", "input") | Out-Null

    if (Test-Path (Join-Path $CacheDir ".git\rebase-apply")) {
        Invoke-Git @("-C", $CacheDir, "am", "--abort") -AllowFail | Out-Null
    }
    Invoke-Git @("-C", $CacheDir, "reset", "--hard") | Out-Null
    Invoke-Git @("-C", $CacheDir, "clean", "-fdx") | Out-Null
    Invoke-Git @("-C", $CacheDir, "fetch", "--tags", "--force", "origin") | Out-Null
    Invoke-Git @("-C", $CacheDir, "checkout", "-f", "-B", "aria2-work", "refs/tags/$Tag") | Out-Null
    [System.IO.File]::WriteAllText($StateFile, $Tag, (New-Object System.Text.UTF8Encoding($false)))

    $rc = Invoke-Git @("-C", $CacheDir, "-c", "user.name=WenHe233", "-c", "user.email=WenHe233@users.noreply.github.com",
                       "am", "--3way", $PatchFiles[0].FullName) -AllowFail
    if ($rc -ne 0) {
        Write-Host "`n[CONFLICT] 3-way merge paused on $Tag. Resolve these files in .upstream-cache:" -ForegroundColor Yellow
        & git -C $CacheDir diff --name-only --diff-filter=U
        Write-Host "`nWhen resolved, run: .\scripts\update-patch.ps1 -Continue" -ForegroundColor Cyan
        exit 1
    }
    Export-VerifiedPatch -TargetTag $Tag
} else {
    if (-not (Test-Path $StateFile)) { throw "No active session found ($StateFile missing). Run .\scripts\update-patch.ps1 first." }
    $TargetTag = [System.IO.File]::ReadAllText($StateFile).Trim()
    $TagSha    = (& git -C $CacheDir rev-parse "refs/tags/$TargetTag^{commit}").Trim()

    # Scan for standard AND diff3/zdiff3 (|||||||) conflict markers BEFORE staging
    $FilesToScan = foreach ($sp in $StagePaths) {
        $fp = Join-Path $CacheDir $sp
        if (Test-Path $fp -PathType Container) { Get-ChildItem -Path $fp -Recurse -File }
        elseif (Test-Path $fp -PathType Leaf)  { Get-Item -Path $fp }
    }
    $MarkerHits = $FilesToScan | Select-String -Pattern '^(<{7}( |$)|\|{7}( |$)|={7}$|>{7}( |$))'
    if ($MarkerHits) {
        $MarkerHits | ForEach-Object { Write-Host "Unresolved marker: $($_.Path):$($_.LineNumber)" -ForegroundColor Red }
        throw "Resolve all conflict markers before running -Continue."
    }

    # Stage ONLY scoped paths (`lib`, `android/app/build.gradle`, `android/app/src/main/AndroidManifest.xml` + optional `-ExtraPaths`), unstage any manual out-of-scope `git add .` pollution
    Invoke-Git (@("-C", $CacheDir, "add", "-A", "--") + $StagePaths) | Out-Null
    Reset-OutOfScopeIndexEntries -BaseSha $TagSha

    $Unmerged = @(& git -C $CacheDir diff --name-only --diff-filter=U | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($Unmerged.Count -gt 0) {
        throw "Unmerged files remain outside staged paths ($($StagePaths -join ', ')): $($Unmerged -join ', '). Pass -ExtraPaths if intentional."
    }

    if (Test-Path (Join-Path $CacheDir ".git\rebase-apply")) {
        Invoke-Git @("-C", $CacheDir, "-c", "user.name=WenHe233", "-c", "user.email=WenHe233@users.noreply.github.com",
                     "am", "--continue") | Out-Null
    }
    Export-VerifiedPatch -TargetTag $TargetTag
}
