[CmdletBinding()]
param(
    [ValidateSet('all', 'basis-only', 'metadata', 'compatibility', 'formal-boundary', 'success', 'runtime-rejection', 'acl-rejection', 'source-rejection', 'transaction-boundary', 'failure-injection', 'reentry-cleanup')]
    [string[]]$Group = @('all'),

    [ValidateSet('all', 'compat-current', 'compat-legacy', 'compat-missing-field', 'compat-unknown-field', 'compat-wrong-type', 'compat-ini-missing-key', 'compat-ini-unknown-key', 'compat-ini-wrong-value', 'compat-unreadable', 'compat-legacy-rejection', 'compat-wrong-type-rejection', 'compat-unreadable-rejection', 'success-and-rerun', 'active-lock', 'owned-ui', 'owned-daemon', 'owned-worker', 'ambiguous-runtime', 'acl-reject', 'owner-reject', 'space-reject', 'adapter-drift', 'tray-drift', 'marker-drift', 'transaction-overlap', 'transaction-unc', 'transaction-reparse', 'inject-preimage', 'inject-package', 'inject-prepare', 'inject-journal', 'inject-secondsnapshot', 'inject-evidencetamper', 'incomplete-rerun', 'evidence-tamper-rerun', 'multiple-transactions')]
    [string[]]$Case = @('all')
)

<#
.SYNOPSIS
Proves PrepareFormal under isolated TEMP fixtures and the read-only production WSL metadata seam.

.DESCRIPTION
Purpose: exercise protected-data compatibility classification, prepare success, rejection, interruption, reentry, integrity sealing, the zero-formal-write boundary, and production WSL stat argument handling.
Inputs: fixed Git objects, generated mixed Frontend/Backend targets and observation JSON below system TEMP, plus formal backend main.py as a read-only metadata witness.
Outputs: one PASS/FAIL result; all fixture evidence is removed before exit.
SSOT Output: process exit code; zero means every prepare-only assertion passed.
Exit codes: 0 pass, 1 assertion, boundary, script, or cleanup failure.
SKIP conditions: none.
FAIL conditions: any wrong compatibility/exit/result/state/count/hash/reentry/boundary result, protected-data mutation, TEMP residue, or production metadata command/parser result.
Order-sensitive checks: formal-boundary and fixture target snapshots are captured before prepare and compared after every case.
Side effects: creates and removes only verified strict children of system TEMP and issues read-only WSL stat calls; never invokes live PrepareFormal, upgrade.bat, Git writes, processes, registry, or runtime changes.
#>

# 這支腳本在做什麼：用 TEMP 假目標證明完整 prepare 契約，並唯讀走過 production WSL metadata 接縫。
# 這支腳本不做什麼：不執行真實 prepare、不建立正式 transaction root，也不測 apply／repair／rollback。
# 常改區塊：compatibility fixture、production metadata 接縫、拒絕案例、故障注入、manifest 與重入斷言。
# 不要亂動的區塊：正式邊界前後 fingerprint、嚴格 TEMP 清理與 0 formal target writes。

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$UpgradeScript = Join-Path $RepoRoot 'scripts\upgrade.ps1'
$UpgradeBat = Join-Path $RepoRoot 'upgrade.bat'
$TempBase = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\', '/')
$SuiteRoot = Join-Path $TempBase ('LaplaceSentryFormalPrepareSmoke-' + [Guid]::NewGuid().ToString('N'))
$OutsideRoot = Join-Path $TempBase ('LaplaceSentryFormalPrepareOutside-' + [Guid]::NewGuid().ToString('N'))
$TemplateRoot = Join-Path $SuiteRoot '_template'
$FormalFrontend = Join-Path $env:LOCALAPPDATA 'LaplaceSentry'
$FormalBackend = '\\wsl.localhost\Ubuntu\home\serpal\.laplace_sentry_backend'
$FormalBackendLinux = '/home/serpal/.laplace_sentry_backend'
$FormalTransactions = Join-Path $env:LOCALAPPDATA 'LaplaceSentryUpgrade'

# 測試橋接：prepare helper 只依賴 Git 輸出契約；smoke 不載入會進入 dispatch 的完整 upgrade.ps1。
function Get-GitOutput {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    $gitExitCode = $null
    $priorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& git -C $RepoRoot @Arguments 2>&1)
        $gitExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $priorPreference
    }
    if ($gitExitCode -ne 0) {
        $detail = @($output | ForEach-Object { [string]$_ }) -join ' '
        throw ('[UPGRADE_GIT_FAIL] git {0} failed exit={1} detail={2}' -f ($Arguments -join ' '), $gitExitCode, $detail)
    }
    return @($output)
}

# 直接載入正式目標與純 basis 判定，避免 smoke test 自帶第二份 formal target。
. (Join-Path $RepoRoot 'scripts\upgrade_formal_prepare.ps1')

$TargetCommit = $FormalUpgradeTargetCommit
$TargetShort = $TargetCommit.Substring(0, 7)
$AdapterCommit = '4f228ae5f31754aa43a918274e3b542b6f0a2144'
$SourceCommit = '971ba498d613c2bb20d46e14855cc0b0a326602a'
$ExpectedAdapterBlob = 'ad49188e2f54c00245f54744e1413cfe83e8d867'
$ExpectedSourceTrayBlob = '13577b3bfa63af7ba320f0a410545503c704b4c2'
$ExpectedTargetTrayBlob = 'bdc98668e3779fa006be5e3c7f05e220776374c2'
$SourceMarker = '1e7bc2b'
$FixedTime = [DateTime]::Parse('2024-01-02T03:04:05.0000000Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
$FrontendAllowlist = @('assets', 'src', 'requirements.txt', 'run_ui.bat', 'run_ui.vbs', 'run_dev_ui.bat')
$BackendAllowlist = @('main.py', 'requirements.txt', 'src')
$JunctionPath = $null
$SelectedGroups = @($Group)
$SelectedCases = @($Case)
$RunAllCases = $SelectedCases -contains 'all'
$RunAllGroups = $SelectedGroups -contains 'all'
$script:FormalBefore = $null

function Test-SmokeGroup {
    param([Parameter(Mandatory = $true)][string]$Name)
    return [bool]($RunAllGroups -or ($SelectedGroups -contains $Name))
}

function Invoke-SmokeGroup {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    if (-not (Test-SmokeGroup $Name)) {
        Write-Output "prepare smoke group: SKIP name=$Name"
        return
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Output "prepare smoke group: START name=$Name"
    try {
        & $Action
        $watch.Stop()
        Write-Output "prepare smoke group: PASS name=$Name duration_ms=$($watch.ElapsedMilliseconds)"
    }
    catch {
        $watch.Stop()
        Write-Output ("prepare smoke group: FAIL name={0} duration_ms={1} error={2}" -f $Name, $watch.ElapsedMilliseconds, $_.Exception.Message)
        throw
    }
}

function Test-SmokeCase {
    param([Parameter(Mandatory = $true)][string]$Name)
    return [bool]($RunAllCases -or ($SelectedCases -contains $Name))
}


function Invoke-SmokeCase {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    if (-not (Test-SmokeCase $Name)) {
        Write-Output "prepare smoke case: SKIP name=$Name"
        return
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-Output "prepare smoke case: START name=$Name"
    try {
        & $Action
        $watch.Stop()
        Write-Output "prepare smoke case: PASS name=$Name duration_ms=$($watch.ElapsedMilliseconds)"
    }
    catch {
        $watch.Stop()
        Write-Output ("prepare smoke case: FAIL name={0} duration_ms={1} error={2}" -f $Name, $watch.ElapsedMilliseconds, $_.Exception.Message)
        throw
    }
}


function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "[ASSERT_FAIL] $Message" }
}

function Assert-ThrowsLike {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [Parameter(Mandatory = $true)][string]$Pattern,
        [Parameter(Mandatory = $true)][string]$Message
    )
    $caught = $null
    try { & $Action }
    catch { $caught = $_ }
    $actual = if ($null -ne $caught) { $caught.Exception.Message } else { '<no exception>' }
    Assert-True ($null -ne $caught -and $actual -match $Pattern) "$Message Actual=$actual"
}

function Assert-ProductionWslMetadataSeam {
    $witnesses = @(
        [pscustomobject]@{ RelativePath = 'main.py'; ExpectEmpty = $false },
        [pscustomobject]@{ RelativePath = 'src/core/__init__.py'; ExpectEmpty = $true }
    )
    foreach ($witness in $witnesses) {
        $relativePath = $witness.RelativePath
        $linuxPath = "$FormalBackendLinux/$relativePath"

        $direct = @(& wsl.exe -d Ubuntu --exec stat -c '%a|%u|%g|%F' -- $linuxPath 2>$null)
        $directExit = $LASTEXITCODE
        Assert-True ($directExit -eq 0 -and $direct.Count -eq 1) "Literal argv control failed. path=$linuxPath exit=$directExit count=$($direct.Count) output=$($direct -join ' | ')"
        $parts = @([string]$direct[0] -split '\|')
        Assert-True ($parts.Count -eq 4 -and @('regular file', 'regular empty file') -contains $parts[3]) "Literal argv control returned malformed metadata: $($direct -join ';')"
        $expectedMode = $parts[0]
        $expectedUid = [int]$parts[1]
        $expectedGid = [int]$parts[2]

        $sizeControl = @(& wsl.exe -d Ubuntu --exec stat -c '%s' -- $linuxPath 2>$null)
        $sizeExit = $LASTEXITCODE
        Assert-True ($sizeExit -eq 0 -and $sizeControl.Count -eq 1) "WSL size control failed. path=$linuxPath exit=$sizeExit count=$($sizeControl.Count)"
        $actualSize = [long]$sizeControl[0]
        Assert-True (($actualSize -eq 0) -eq $witness.ExpectEmpty) "Formal backend witness has the wrong empty/non-empty shape: $linuxPath"

        # This production helper call is the contract under test; the direct stat call above is only its read-only control.
        $metadata = Get-FormalPrepareWslFileMetadata -LinuxPath $linuxPath
        Assert-True ($metadata.exists -and $metadata.posix_mode -eq $expectedMode -and $metadata.uid -eq $expectedUid -and $metadata.gid -eq $expectedGid) "Production metadata helper diverged from the literal argv control: $relativePath"
    }

    $ordinary = ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular file') -ExitCode 0 -LinuxPath '/synthetic/ordinary'
    $emptyOrdinary = ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular empty file') -ExitCode 0 -LinuxPath '/synthetic/empty-ordinary'
    Assert-True ($ordinary.posix_mode -eq '755' -and $ordinary.uid -eq 1000 -and $ordinary.gid -eq 1000) 'Synthetic regular file metadata was not parsed exactly.'
    Assert-True ($emptyOrdinary.posix_mode -eq '755' -and $emptyOrdinary.uid -eq 1000 -and $emptyOrdinary.gid -eq 1000) 'Synthetic regular empty file metadata was not parsed exactly.'

    $missing = "/tmp/LaplaceSentryWslMetadataMissing-$([Guid]::NewGuid().ToString('N'))"
    Assert-ThrowsLike { Get-FormalPrepareWslFileMetadata -LinuxPath $missing } 'UPGRADE_PREPARE_SOURCE_FAIL' 'A failed production stat command was accepted.'
    Assert-ThrowsLike { Get-FormalPrepareWslFileMetadata -LinuxPath '/tmp' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'A non-regular WSL path was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000') -ExitCode 0 -LinuxPath '/synthetic/incomplete' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Incomplete metadata was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|directory') -ExitCode 0 -LinuxPath '/synthetic/directory' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Directory metadata was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|symbolic link') -ExitCode 0 -LinuxPath '/synthetic/symlink' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Symlink metadata was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular sparse file') -ExitCode 0 -LinuxPath '/synthetic/unknown' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Unknown file type metadata was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('seven|1000|1000|regular file') -ExitCode 0 -LinuxPath '/synthetic/nonnumeric' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Illegal numeric metadata was accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular file|extra') -ExitCode 0 -LinuxPath '/synthetic/extra-field' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Extra metadata fields were accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular file', 'extra') -ExitCode 0 -LinuxPath '/synthetic/multiple' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'Multiple metadata lines were accepted.'
    Assert-ThrowsLike { ConvertFrom-FormalPrepareWslStat -StatOutput @('755|1000|1000|regular file') -ExitCode 1 -LinuxPath '/synthetic/stat-failure' } 'UPGRADE_PREPARE_SOURCE_FAIL' 'A failed stat exit code was accepted.'
}

function Assert-CheckpointBasisContract {
    $followUp = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $sourceCheckpoint = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    $sourceTree = 'cccccccccccccccccccccccccccccccccccccccc'
    Assert-True ($FormalUpgradeTargetCommit -eq '08bb6641ac042c6ce20ec92501f6814fe9f22fac') 'Decision 312 formal payload target is not exact current main.'
    Assert-True ($FormalPrepareCumulativePaths.Count -eq 8) 'Decision 331 cumulative path set is not exactly eight files.'
    $chain = @{ ExistingParent=$FormalPrepareOriginMainHead; ExistingPaths=$FormalPrepareExistingCheckpointPaths; PreflightParent=$FormalPrepareExistingCheckpointHead; PreflightPaths=$FormalPreparePreflightCheckpointPaths; FollowUpParent=$FormalPreparePreflightCheckpointHead; FollowUpPaths=$FormalPrepareFollowUpPaths; RequireFollowUp=$true }
    Assert-True (Test-FormalPrepareSourceChainShape @chain) 'The exact three-segment source chain was rejected.'
    $bad = $chain.Clone(); $bad.ExistingParent = ('d' * 40); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Wrong 08bb664 -> bf8f57b parent was accepted.'
    $bad = $chain.Clone(); $bad.ExistingPaths = @($FormalPrepareExistingCheckpointPaths | Select-Object -Skip 1); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Incomplete first segment was accepted.'
    $bad = $chain.Clone(); $bad.PreflightParent = ('d' * 40); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Wrong bf8f57b -> c7aa16c parent was accepted.'
    $bad = $chain.Clone(); $bad.PreflightPaths = @($FormalPreparePreflightCheckpointPaths + 'unexpected.txt'); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Extra second-segment path was accepted.'
    $bad = $chain.Clone(); $bad.FollowUpParent = ('d' * 40); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Wrong c7aa16c -> follow-up parent was accepted.'
    $bad = $chain.Clone(); $bad.FollowUpPaths = @(($FormalPrepareFollowUpPaths | Select-Object -Skip 1) + 'README.md'); Assert-True (-not (Test-FormalPrepareSourceChainShape @bad)) 'Substituted follow-up path was accepted.'

    Assert-True (Test-FormalPrepareApprovedMergeShape -ParentHeads @($FormalPrepareOriginMainHead, $followUp) -ChangedPaths $FormalPrepareCumulativePaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceChainValid $true) 'Exact future merge shape was rejected.'
    Assert-True (-not (Test-FormalPrepareApprovedMergeShape -ParentHeads @($FormalPrepareExistingCheckpointHead, $followUp) -ChangedPaths $FormalPrepareCumulativePaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceChainValid $true)) 'Old synthetic [bf8f57b, follow-up] merge was accepted.'
    Assert-True (-not (Test-FormalPrepareApprovedMergeShape -ParentHeads @($FormalPrepareOriginMainHead, $followUp) -ChangedPaths ($FormalPrepareCumulativePaths | Select-Object -Skip 1) -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceChainValid $true)) 'Merge missing a cumulative path was accepted.'
    Assert-True (-not (Test-FormalPrepareApprovedMergeShape -ParentHeads @($FormalPrepareOriginMainHead, $followUp) -ChangedPaths $FormalPrepareCumulativePaths -CurrentTree ('d' * 40) -ApprovedSourceTree $sourceTree -SourceChainValid $true)) 'Merge tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPrepareApprovedMergeShape -ParentHeads @($FormalPrepareOriginMainHead, $followUp) -ChangedPaths $FormalPrepareCumulativePaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceChainValid $false)) 'Merge with an invalid source chain was accepted.'

    Assert-True ($FormalPrepareMergedMainHead -eq '8baf0d70d0b76069d12bf70e1342aca3d08432ac') 'Current merged-main anchor drifted.'
    Assert-True ($FormalPrepareCurrentCutPaths.Count -eq 7) 'Current cut is not exactly seven files.'
    Assert-True (Test-FormalPrepareCurrentSourceCheckpointShape -ParentHeads @($FormalPrepareMergedMainHead) -ChangedPaths $FormalPrepareCurrentCutPaths) 'Exact direct-child checkpoint shape was rejected.'
    Assert-True (-not (Test-FormalPrepareCurrentSourceCheckpointShape -ParentHeads @($FormalPrepareOriginMainHead) -ChangedPaths $FormalPrepareCurrentCutPaths)) 'Sibling checkpoint shape was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentSourceCheckpointShape -ParentHeads @($sourceCheckpoint) -ChangedPaths $FormalPrepareCurrentCutPaths)) 'Grandchild checkpoint shape was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentSourceCheckpointShape -ParentHeads @($FormalPrepareMergedMainHead) -ChangedPaths ($FormalPrepareCurrentCutPaths | Select-Object -Skip 1))) 'Checkpoint missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentSourceCheckpointShape -ParentHeads @($FormalPrepareMergedMainHead) -ChangedPaths ($FormalPrepareCurrentCutPaths + 'unexpected.txt'))) 'Checkpoint with an extra path was accepted.'

    Assert-True (Test-FormalPrepareCurrentMergeShape -ParentHeads @($FormalPrepareMergedMainHead, $sourceCheckpoint) -ChangedPaths $FormalPrepareCurrentCutPaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceCheckpointValid $true) 'Exact current future merge shape was rejected.'
    Assert-True (-not (Test-FormalPrepareCurrentMergeShape -ParentHeads @($sourceCheckpoint, $FormalPrepareMergedMainHead) -ChangedPaths $FormalPrepareCurrentCutPaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceCheckpointValid $true)) 'Wrong parent order was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentMergeShape -ParentHeads @($FormalPrepareMergedMainHead, $sourceCheckpoint) -ChangedPaths ($FormalPrepareCurrentCutPaths | Select-Object -Skip 1) -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceCheckpointValid $true)) 'Current merge missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentMergeShape -ParentHeads @($FormalPrepareMergedMainHead, $sourceCheckpoint) -ChangedPaths ($FormalPrepareCurrentCutPaths + 'unexpected.txt') -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceCheckpointValid $true)) 'Current merge with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentMergeShape -ParentHeads @($FormalPrepareMergedMainHead, $sourceCheckpoint) -ChangedPaths $FormalPrepareCurrentCutPaths -CurrentTree ('d' * 40) -ApprovedSourceTree $sourceTree -SourceCheckpointValid $true)) 'Current merge tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPrepareCurrentMergeShape -ParentHeads @($FormalPrepareMergedMainHead, $sourceCheckpoint) -ChangedPaths $FormalPrepareCurrentCutPaths -CurrentTree $sourceTree -ApprovedSourceTree $sourceTree -SourceCheckpointValid $false)) 'Current merge with an invalid source checkpoint was accepted.'

    Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty ($FormalPrepareCurrentCutPaths + @('.gitignore', 'Frontend/src/backend/adapter.py')) -FixtureMode $true -BasisKind 'merged-main'
    Assert-FormalPrepareRepoState -CurrentHead $sourceCheckpoint -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty @('.gitignore', 'Frontend/src/backend/adapter.py') -FixtureMode $true -BasisKind 'source-checkpoint'
    Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty @('.gitignore', 'Frontend/src/backend/adapter.py') -FixtureMode $false -BasisKind 'merged-main'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty ($FormalPrepareCurrentCutPaths | Select-Object -Skip 1) -FixtureMode $true -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Pre-checkpoint fixture missing a dirty path was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty ($FormalPrepareCurrentCutPaths + 'unexpected.txt') -FixtureMode $true -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Pre-checkpoint fixture with arbitrary dirty was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $sourceCheckpoint -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty @($FormalPrepareCurrentCutPaths[0]) -FixtureMode $true -BasisKind 'source-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Checkpoint fixture retained a current-cut dirty path.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareOriginMainHead -Staged @() -Dirty $FormalPrepareCurrentCutPaths -FixtureMode $true -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Fixture origin drift was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @('scripts/upgrade_formal_prepare.ps1') -Dirty $FormalPrepareCurrentCutPaths -FixtureMode $true -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Staged changes were accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareOriginMainHead -Staged @() -Dirty @() -FixtureMode $false -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Live origin drift was accepted despite exact merged basis.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $FormalPrepareMergedMainHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty @($FormalPrepareCurrentCutPaths[0]) -FixtureMode $false -BasisKind 'merged-main' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Live current-cut dirty was accepted.'
    Write-Output 'prepare ruled basis seam: PASS legacy=08bb664-bf8f57b-c7aa16c-691b619-8baf0d70 current=seven-path-direct-child future-merge=exact'

    # --- active anchor 線：非遞迴 exact shape 的正反矩陣 ---
    # 全部直接對 shape helper 施測，不經 Assert-FormalPrepareCheckpointBasis，故不受自身 gate 影響。
    $anchorHead = $FormalPrepareActiveAnchorHead
    $anchorParents = $FormalPrepareActiveAnchorParents
    $anchorTree = $FormalPrepareActiveAnchorTree
    $anchorPaths = $FormalPrepareActiveAnchorPaths
    $anchorArgs = @{ CurrentHead = $anchorHead; ParentHeads = $anchorParents; ChangedPaths = $anchorPaths; CurrentTree = $anchorTree; SourceTree = $anchorTree }

    Assert-True ($anchorPaths.Count -eq 4) 'Active anchor cut is not exactly four files.'
    Assert-True ($FormalPrepareActiveCutPaths.Count -eq 2) 'Active cut is not exactly two files.'
    Assert-True ($FormalUpgradeTargetCommit -eq '08bb6641ac042c6ce20ec92501f6814fe9f22fac') 'Payload target drifted from the ruled commit.'
    Assert-True ($anchorHead -ne $FormalUpgradeTargetCommit) 'Execution basis and payload target must stay distinct.'

    # 正向：exact shape 必須被接受
    Assert-True (Test-FormalPrepareActiveAnchorShape @anchorArgs) 'Exact active anchor shape was rejected.'
    # 反例：錯 HEAD
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead ('f' * 40) -ParentHeads $anchorParents -ChangedPaths $anchorPaths -CurrentTree $anchorTree -SourceTree $anchorTree)) 'Arbitrary head was accepted as the active anchor.'
    # 反例：反序 parents
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads @($anchorParents[1], $anchorParents[0]) -ChangedPaths $anchorPaths -CurrentTree $anchorTree -SourceTree $anchorTree)) 'Reversed anchor parent order was accepted.'
    # 反例：單 parent
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads @($anchorParents[0]) -ChangedPaths $anchorPaths -CurrentTree $anchorTree -SourceTree $anchorTree)) 'Single-parent anchor was accepted.'
    # 反例：缺 path／多 path
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads $anchorParents -ChangedPaths ($anchorPaths | Select-Object -Skip 1) -CurrentTree $anchorTree -SourceTree $anchorTree)) 'Anchor missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads $anchorParents -ChangedPaths ($anchorPaths + 'unexpected.txt') -CurrentTree $anchorTree -SourceTree $anchorTree)) 'Anchor with an extra path was accepted.'
    # 反例：錯 tree／source tree 不等價
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads $anchorParents -ChangedPaths $anchorPaths -CurrentTree ('d' * 40) -SourceTree ('d' * 40))) 'Anchor tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveAnchorShape -CurrentHead $anchorHead -ParentHeads $anchorParents -ChangedPaths $anchorPaths -CurrentTree $anchorTree -SourceTree ('d' * 40))) 'Anchor merge dragging extra content was accepted.'

    # active source checkpoint：單 parent 必須是 active anchor，且精確兩路徑
    Assert-True (Test-FormalPrepareActiveSourceCheckpointShape -ParentHeads @($anchorHead) -ChangedPaths $FormalPrepareActiveCutPaths) 'Exact active source checkpoint was rejected.'
    Assert-True (-not (Test-FormalPrepareActiveSourceCheckpointShape -ParentHeads @($FormalPrepareMergedMainHead) -ChangedPaths $FormalPrepareActiveCutPaths)) 'Legacy-parent checkpoint was accepted on the active line.'
    Assert-True (-not (Test-FormalPrepareActiveSourceCheckpointShape -ParentHeads @($anchorHead) -ChangedPaths ($FormalPrepareActiveCutPaths | Select-Object -Skip 1))) 'Active checkpoint missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveSourceCheckpointShape -ParentHeads @($anchorHead) -ChangedPaths ($FormalPrepareActiveCutPaths + 'unexpected.txt'))) 'Active checkpoint with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveSourceCheckpointShape -ParentHeads @($anchorHead, $anchorHead) -ChangedPaths $FormalPrepareActiveCutPaths)) 'Two-parent active checkpoint was accepted.'

    # active merge：parents 必須依序 [anchor, source checkpoint]，兩路徑，tree 等於 source tree
    $activeSourceCkpt = 'c' * 40
    $activeSourceTree = 'e' * 40
    Assert-True (Test-FormalPrepareActiveMergeShape -ParentHeads @($anchorHead, $activeSourceCkpt) -ChangedPaths $FormalPrepareActiveCutPaths -CurrentTree $activeSourceTree -SourceTree $activeSourceTree -SourceCheckpointValid $true) 'Exact active merge shape was rejected.'
    Assert-True (-not (Test-FormalPrepareActiveMergeShape -ParentHeads @($activeSourceCkpt, $anchorHead) -ChangedPaths $FormalPrepareActiveCutPaths -CurrentTree $activeSourceTree -SourceTree $activeSourceTree -SourceCheckpointValid $true)) 'Reversed active merge parent order was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveMergeShape -ParentHeads @($anchorHead, $activeSourceCkpt) -ChangedPaths ($FormalPrepareActiveCutPaths | Select-Object -Skip 1) -CurrentTree $activeSourceTree -SourceTree $activeSourceTree -SourceCheckpointValid $true)) 'Active merge missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveMergeShape -ParentHeads @($anchorHead, $activeSourceCkpt) -ChangedPaths ($FormalPrepareActiveCutPaths + 'unexpected.txt') -CurrentTree $activeSourceTree -SourceTree $activeSourceTree -SourceCheckpointValid $true)) 'Active merge with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveMergeShape -ParentHeads @($anchorHead, $activeSourceCkpt) -ChangedPaths $FormalPrepareActiveCutPaths -CurrentTree ('d' * 40) -SourceTree $activeSourceTree -SourceCheckpointValid $true)) 'Active merge tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPrepareActiveMergeShape -ParentHeads @($anchorHead, $activeSourceCkpt) -ChangedPaths $FormalPrepareActiveCutPaths -CurrentTree $activeSourceTree -SourceTree $activeSourceTree -SourceCheckpointValid $false)) 'Active merge with an invalid source checkpoint was accepted.'

    # repo state：active 線的 origin／dirty／branch 規則
    Assert-FormalPrepareRepoState -CurrentHead $anchorHead -OriginMain $anchorHead -Staged @() -Dirty ($FormalPrepareActiveCutPaths + @('.gitignore')) -FixtureMode $true -BasisKind 'active-anchor'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $anchorHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty $FormalPrepareActiveCutPaths -FixtureMode $true -BasisKind 'active-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active fixture origin drift was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $anchorHead -OriginMain $anchorHead -Staged @() -Dirty ($FormalPrepareActiveCutPaths | Select-Object -Skip 1) -FixtureMode $true -BasisKind 'active-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active pre-checkpoint fixture missing a dirty path was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $activeSourceCkpt -OriginMain $anchorHead -Staged @() -Dirty @($FormalPrepareActiveCutPaths[0]) -FixtureMode $true -BasisKind 'active-source-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active checkpoint fixture retained a cut dirty path.'
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareActiveWorkingBranch -FixtureMode $true) -eq $FormalPrepareActiveWorkingBranch) 'Active fixture working branch was rejected.'

    # post-merge origin guard：active-merge 的 origin 必須等於該 merge HEAD 自身。
    # 合併一旦發生 origin/main 必然前進，故不能再要求等於 anchor；但仍須 fail-closed。
    $activeMergeHead = 'b' * 40
    Assert-FormalPrepareRepoState -CurrentHead $activeMergeHead -OriginMain $activeMergeHead -Staged @() -Dirty @('.gitignore') -FixtureMode $true -BasisKind 'active-merge'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $activeMergeHead -OriginMain $anchorHead -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'active-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active merge with a stale anchor origin was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $activeMergeHead -OriginMain ('9' * 40) -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'active-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active merge with an arbitrary origin was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $activeMergeHead -OriginMain $FormalPrepareMergedMainHead -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'active-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active merge with a legacy-chain origin was accepted.'
    # pre-merge 形狀不得因本次分流而放寬：仍須等於 anchor，且不接受「等於自身 HEAD」。
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $activeSourceCkpt -OriginMain $activeSourceCkpt -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'active-source-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Active source checkpoint accepted origin equal to its own head.'

    Write-Output 'prepare active basis seam: PASS anchor=a59271f6 parents=exact-ordered paths=four tree=source-equal checkpoint=two-path merge=exact postmerge-origin=head-bound'

    # --- post-merge 三態 progression（PR #6 合併後）---
    # 目的是讓「合併後還要在該 main 上繼續施工」可被完整表達；缺任一態，下一刀就會再撞同源盲區。
    $pmHead = $FormalPreparePostMergeAnchorHead
    $pmParents = $FormalPreparePostMergeAnchorParents
    $pmTree = $FormalPreparePostMergeAnchorTree
    $pmPaths = $FormalPreparePostMergeAnchorPaths
    $pmArgs = @{ CurrentHead = $pmHead; ParentHeads = $pmParents; ChangedPaths = $pmPaths; CurrentTree = $pmTree; SourceTree = $pmTree }

    Assert-True ($pmPaths.Count -eq 2) 'Post-merge anchor cut is not exactly two files.'
    Assert-True ($FormalPreparePostMergeCutPaths.Count -eq 2) 'Post-merge cut is not exactly two files.'
    Assert-True ($pmHead -ne $FormalPrepareActiveAnchorHead) 'Post-merge anchor must differ from the active anchor.'
    Assert-True ($pmHead -ne $FormalUpgradeTargetCommit) 'Execution basis and payload target must stay distinct.'

    # 態一：anchor —— exact shape 成立才接受
    Assert-True (Test-FormalPreparePostMergeAnchorShape @pmArgs) 'Exact post-merge anchor shape was rejected.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead ('f' * 40) -ParentHeads $pmParents -ChangedPaths $pmPaths -CurrentTree $pmTree -SourceTree $pmTree)) 'Arbitrary head was accepted as the post-merge anchor.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads @($pmParents[1], $pmParents[0]) -ChangedPaths $pmPaths -CurrentTree $pmTree -SourceTree $pmTree)) 'Reversed post-merge parent order was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads @($pmParents[0]) -ChangedPaths $pmPaths -CurrentTree $pmTree -SourceTree $pmTree)) 'Single-parent post-merge anchor was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads $pmParents -ChangedPaths ($pmPaths | Select-Object -Skip 1) -CurrentTree $pmTree -SourceTree $pmTree)) 'Post-merge anchor missing a path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads $pmParents -ChangedPaths ($pmPaths + 'unexpected.txt') -CurrentTree $pmTree -SourceTree $pmTree)) 'Post-merge anchor with an extra path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads $pmParents -ChangedPaths $pmPaths -CurrentTree ('d' * 40) -SourceTree ('d' * 40))) 'Post-merge anchor tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeAnchorShape -CurrentHead $pmHead -ParentHeads $pmParents -ChangedPaths $pmPaths -CurrentTree $pmTree -SourceTree ('d' * 40))) 'Post-merge anchor dragging extra content was accepted.'

    # 態二：source checkpoint —— 單 parent 必須是 post-merge anchor，精確兩路徑
    $pmCkpt = '7' * 40
    $pmCkptTree = '8' * 40
    Assert-True (Test-FormalPreparePostMergeSourceCheckpointShape -ParentHeads @($pmHead) -ChangedPaths $FormalPreparePostMergeCutPaths) 'Exact post-merge source checkpoint was rejected.'
    Assert-True (-not (Test-FormalPreparePostMergeSourceCheckpointShape -ParentHeads @($FormalPrepareActiveAnchorHead) -ChangedPaths $FormalPreparePostMergeCutPaths)) 'Active-anchor parent was accepted on the post-merge line.'
    Assert-True (-not (Test-FormalPreparePostMergeSourceCheckpointShape -ParentHeads @($pmHead) -ChangedPaths ($FormalPreparePostMergeCutPaths | Select-Object -Skip 1))) 'Post-merge checkpoint missing a path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeSourceCheckpointShape -ParentHeads @($pmHead) -ChangedPaths ($FormalPreparePostMergeCutPaths + 'unexpected.txt'))) 'Post-merge checkpoint with an extra path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeSourceCheckpointShape -ParentHeads @($pmHead, $pmHead) -ChangedPaths $FormalPreparePostMergeCutPaths)) 'Two-parent post-merge checkpoint was accepted.'

    # 態三：merge —— parents 依序 [anchor, checkpoint]，兩路徑，tree 等於 source tree
    Assert-True (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmHead, $pmCkpt) -ChangedPaths $FormalPreparePostMergeCutPaths -CurrentTree $pmCkptTree -SourceTree $pmCkptTree -SourceCheckpointValid $true) 'Exact post-merge merge shape was rejected.'
    Assert-True (-not (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmCkpt, $pmHead) -ChangedPaths $FormalPreparePostMergeCutPaths -CurrentTree $pmCkptTree -SourceTree $pmCkptTree -SourceCheckpointValid $true)) 'Reversed post-merge merge parent order was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmHead, $pmCkpt) -ChangedPaths ($FormalPreparePostMergeCutPaths | Select-Object -Skip 1) -CurrentTree $pmCkptTree -SourceTree $pmCkptTree -SourceCheckpointValid $true)) 'Post-merge merge missing a path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmHead, $pmCkpt) -ChangedPaths ($FormalPreparePostMergeCutPaths + 'unexpected.txt') -CurrentTree $pmCkptTree -SourceTree $pmCkptTree -SourceCheckpointValid $true)) 'Post-merge merge with an extra path was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmHead, $pmCkpt) -ChangedPaths $FormalPreparePostMergeCutPaths -CurrentTree ('d' * 40) -SourceTree $pmCkptTree -SourceCheckpointValid $true)) 'Post-merge merge tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPreparePostMergeMergeShape -ParentHeads @($pmHead, $pmCkpt) -ChangedPaths $FormalPreparePostMergeCutPaths -CurrentTree $pmCkptTree -SourceTree $pmCkptTree -SourceCheckpointValid $false)) 'Post-merge merge with an invalid source checkpoint was accepted.'

    # repo state：三態各自的 origin／dirty 規則
    # anchor＝前 checkpoint 狀態，必須攜帶精確兩檔全集 dirty
    Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain $pmHead -Staged @() -Dirty ($FormalPreparePostMergeCutPaths + @('.gitignore')) -FixtureMode $true -BasisKind 'postmerge-anchor'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain $pmHead -Staged @() -Dirty ($FormalPreparePostMergeCutPaths | Select-Object -Skip 1) -FixtureMode $true -BasisKind 'postmerge-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge anchor with partial dirty was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain $pmHead -Staged @() -Dirty ($FormalPreparePostMergeCutPaths + 'unexpected.txt') -FixtureMode $true -BasisKind 'postmerge-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge anchor with extra dirty was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain $pmHead -Staged @('scripts/upgrade_formal_prepare.ps1') -Dirty $FormalPreparePostMergeCutPaths -FixtureMode $true -BasisKind 'postmerge-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge anchor with staged files was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain $FormalPrepareActiveAnchorHead -Staged @() -Dirty $FormalPreparePostMergeCutPaths -FixtureMode $true -BasisKind 'postmerge-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge anchor with stale active-anchor origin was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmHead -OriginMain ('9' * 40) -Staged @() -Dirty $FormalPreparePostMergeCutPaths -FixtureMode $true -BasisKind 'postmerge-anchor' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge anchor with arbitrary origin was accepted.'
    # source checkpoint／merge＝已提交形狀，不得殘留 cut dirty
    Assert-FormalPrepareRepoState -CurrentHead $pmCkpt -OriginMain $pmHead -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'postmerge-source-checkpoint'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmCkpt -OriginMain $pmHead -Staged @() -Dirty @($FormalPreparePostMergeCutPaths[0]) -FixtureMode $true -BasisKind 'postmerge-source-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge checkpoint retained a cut dirty path.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmCkpt -OriginMain $pmCkpt -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'postmerge-source-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge checkpoint accepted origin equal to its own head.'
    $pmMergeHead = '6' * 40
    Assert-FormalPrepareRepoState -CurrentHead $pmMergeHead -OriginMain $pmMergeHead -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'postmerge-merge'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmMergeHead -OriginMain $pmHead -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'postmerge-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge merge with a stale anchor origin was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $pmMergeHead -OriginMain $pmMergeHead -Staged @() -Dirty @($FormalPreparePostMergeCutPaths[0]) -FixtureMode $true -BasisKind 'postmerge-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Post-merge merge retained a cut dirty path.'
    # branch：三態前兩態須為精確修補 branch
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPreparePostMergeFixBranch -FixtureMode $true) -eq $FormalPreparePostMergeFixBranch) 'Post-merge fix branch was rejected.'

    Write-Output 'prepare postmerge basis seam: PASS anchor=4e390ead parents=exact-ordered paths=two tree=source-equal checkpoint=two-path merge=exact origin=kind-bound dirty=stage-bound'

    # --- PR #9 source-history progression：cb9 → exact e9 → two-file follow-up → normal merge ---
    $shAnchor = $FormalPrepareSourceHistoryAnchorHead
    $shCheckpoint = $FormalPrepareSourceHistoryCheckpointHead
    $shCheckpointTree = $FormalPrepareSourceHistoryCheckpointTree
    $shFollowUp = '1' * 40
    $shFollowUpTree = '2' * 40
    $shMerge = '3' * 40

    Assert-True ($FormalPrepareSourceHistoryCheckpointPaths.Count -eq 7) 'Source-history checkpoint is not exactly seven files.'
    Assert-True ($FormalPrepareSourceHistoryFollowUpPaths.Count -eq 2) 'Source-history follow-up is not exactly two files.'
    Assert-True ($FormalPrepareSourceHistoryCumulativePaths.Count -eq 9) 'Source-history cumulative merge set is not exactly nine files.'

    Assert-True (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead $shCheckpoint -ParentHeads @($shAnchor) -ChangedPaths $FormalPrepareSourceHistoryCheckpointPaths -CurrentTree $shCheckpointTree) 'Exact e9 source-history checkpoint was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead ('f' * 40) -ParentHeads @($shAnchor) -ChangedPaths $FormalPrepareSourceHistoryCheckpointPaths -CurrentTree $shCheckpointTree)) 'Arbitrary source-history checkpoint head was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead $shCheckpoint -ParentHeads @($FormalPreparePostMergeAnchorHead) -ChangedPaths $FormalPrepareSourceHistoryCheckpointPaths -CurrentTree $shCheckpointTree)) 'Wrong source-history checkpoint parent was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead $shCheckpoint -ParentHeads @($shAnchor) -ChangedPaths ($FormalPrepareSourceHistoryCheckpointPaths | Select-Object -Skip 1) -CurrentTree $shCheckpointTree)) 'Source-history checkpoint missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead $shCheckpoint -ParentHeads @($shAnchor) -ChangedPaths ($FormalPrepareSourceHistoryCheckpointPaths + 'unexpected.txt') -CurrentTree $shCheckpointTree)) 'Source-history checkpoint with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryCheckpointShape -CurrentHead $shCheckpoint -ParentHeads @($shAnchor) -ChangedPaths $FormalPrepareSourceHistoryCheckpointPaths -CurrentTree ('d' * 40))) 'Source-history checkpoint tree drift was accepted.'

    Assert-True (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shCheckpoint) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths) 'Exact source-history follow-up was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shAnchor) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths)) 'Squash/rebase-shaped follow-up was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shCheckpoint, $shAnchor) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths)) 'Two-parent follow-up was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shCheckpoint) -ChangedPaths ($FormalPrepareSourceHistoryFollowUpPaths | Select-Object -Skip 1))) 'Source-history follow-up missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shCheckpoint) -ChangedPaths ($FormalPrepareSourceHistoryFollowUpPaths + 'unexpected.txt'))) 'Source-history follow-up with an extra path was accepted.'

    Assert-True (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shFollowUp) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shFollowUpTree -SourceTree $shFollowUpTree -SourceFollowUpValid $true) 'Exact source-history normal merge was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shFollowUp, $shAnchor) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shFollowUpTree -SourceTree $shFollowUpTree -SourceFollowUpValid $true)) 'Reversed source-history merge parent order was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shFollowUp) -ChangedPaths ($FormalPrepareSourceHistoryCumulativePaths | Select-Object -Skip 1) -CurrentTree $shFollowUpTree -SourceTree $shFollowUpTree -SourceFollowUpValid $true)) 'Source-history merge missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shFollowUp) -ChangedPaths ($FormalPrepareSourceHistoryCumulativePaths + 'unexpected.txt') -CurrentTree $shFollowUpTree -SourceTree $shFollowUpTree -SourceFollowUpValid $true)) 'Source-history merge with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shFollowUp) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree ('d' * 40) -SourceTree $shFollowUpTree -SourceFollowUpValid $true)) 'Source-history merge tree mismatch was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shFollowUp) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shFollowUpTree -SourceTree $shFollowUpTree -SourceFollowUpValid $false)) 'Source-history merge with an invalid/stale follow-up was accepted.'

    Assert-True ((Assert-FormalPrepareCheckpointBasis -CurrentHead $shAnchor) -eq 'postmerge-merge') 'Existing cb9 anchor entered the source-history merge branch.'
    Assert-True ((Assert-FormalPrepareCheckpointBasis -CurrentHead $shCheckpoint) -eq 'sourcehistory-checkpoint') 'Exact e9 checkpoint was not accepted after the first-parent guard.'

    Assert-FormalPrepareRepoState -CurrentHead $shCheckpoint -OriginMain $shAnchor -Staged @() -Dirty $FormalPrepareSourceHistoryFollowUpPaths -FixtureMode $true -BasisKind 'sourcehistory-checkpoint'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $shCheckpoint -OriginMain $shAnchor -Staged @() -Dirty ($FormalPrepareSourceHistoryFollowUpPaths | Select-Object -Skip 1) -FixtureMode $true -BasisKind 'sourcehistory-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Source-history checkpoint accepted a partial follow-up dirty set.'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $shCheckpoint -OriginMain $shCheckpoint -Staged @() -Dirty $FormalPrepareSourceHistoryFollowUpPaths -FixtureMode $true -BasisKind 'sourcehistory-checkpoint' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Source-history checkpoint accepted stale origin equal to itself.'
    Assert-FormalPrepareRepoState -CurrentHead $shFollowUp -OriginMain $shAnchor -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'sourcehistory-followup'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $shFollowUp -OriginMain $shAnchor -Staged @() -Dirty @($FormalPrepareSourceHistoryFollowUpPaths[0]) -FixtureMode $true -BasisKind 'sourcehistory-followup' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Source-history follow-up retained dirty basis files.'
    Assert-FormalPrepareRepoState -CurrentHead $shMerge -OriginMain $shMerge -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'sourcehistory-merge'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $shMerge -OriginMain $shAnchor -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'sourcehistory-merge' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Source-history merge accepted stale anchor origin.'
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareSourceHistoryBranch -FixtureMode $true) -eq $FormalPrepareSourceHistoryBranch) 'Source-history fixture branch was rejected.'

    Write-Output 'prepare source-history progression seam: PASS anchor=cb9ae02d checkpoint=e9f4520 exact-seven followup=exact-two merge=normal-exact-nine tree=source-equal origin=kind-bound'

    # --- PR #9 實際鏈的精確第二層：e9 → 6969579（單層）→ 2279018，merge [cb9, 2279018] ---
    # 合成形狀只證明判定邏輯；下方另以本機真實 Git 物件逐段驗證，兩者都要成立。
    $shFirst = $FormalPrepareSourceHistoryFirstFollowUpHead
    $shSecond = $FormalPrepareSourceHistorySecondFollowUpHead
    $shSecondTree = $FormalPrepareSourceHistorySecondFollowUpTree
    $shRealMerge = '97d4eef2262a5fd460afda6042ec7667f33b938c'

    Assert-True (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shFirst) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree $shSecondTree) 'Exact second-layer follow-up was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead ('f' * 40) -ParentHeads @($shFirst) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree $shSecondTree)) 'Arbitrary look-alike second-layer head was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shCheckpoint) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree $shSecondTree)) 'Second layer parented directly on e9 was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @('e' * 40) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree $shSecondTree)) 'Second layer with an unapproved parent was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shFirst, $shAnchor) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree $shSecondTree)) 'Two-parent second layer was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shFirst) -ChangedPaths ($FormalPrepareSourceHistoryFollowUpPaths | Select-Object -Skip 1) -CurrentTree $shSecondTree)) 'Second layer missing a path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shFirst) -ChangedPaths ($FormalPrepareSourceHistoryFollowUpPaths + 'unexpected.txt') -CurrentTree $shSecondTree)) 'Second layer with an extra path was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistorySecondFollowUpShape -CurrentHead $shSecond -ParentHeads @($shFirst) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths -CurrentTree ('d' * 40))) 'Second layer tree drift was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryFollowUpShape -ParentHeads @($shFirst) -ChangedPaths $FormalPrepareSourceHistoryFollowUpPaths)) 'Single-layer follow-up shape accepted a second-layer parent; arbitrary depth must stay closed.'

    # 真實 Git 物件：逐段祖先、檔案集合與 tree。
    Assert-True (Test-FormalPrepareSourceHistoryApprovedFollowUp -Commit $shFirst) 'Real single-layer follow-up 6969579 was rejected.'
    Assert-True (Test-FormalPrepareSourceHistoryApprovedFollowUp -Commit $shSecond) 'Real second-layer follow-up 2279018 was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryApprovedFollowUp -Commit $shCheckpoint)) 'Real e9 checkpoint was accepted as a follow-up source.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryApprovedFollowUp -Commit $shAnchor)) 'Real cb9 anchor was accepted as a follow-up source.'
    Assert-True ((Assert-FormalPrepareCheckpointBasis -CurrentHead $shFirst) -eq 'sourcehistory-followup') 'Real 6969579 was not classified as source-history follow-up.'
    Assert-True ((Assert-FormalPrepareCheckpointBasis -CurrentHead $shSecond) -eq 'sourcehistory-followup') 'Real 2279018 was not classified as source-history follow-up.'
    Assert-True ((Assert-FormalPrepareCheckpointBasis -CurrentHead $shRealMerge) -eq 'sourcehistory-merge') 'Real PR #9 merge 97d4eef was not classified as source-history merge.'

    # 真實 merge 形狀的反例：父序顛倒、tree 不等於來源、改檔集合不符、來源未核定。
    Assert-True (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shSecond) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shSecondTree -SourceTree $shSecondTree -SourceFollowUpValid $true) 'Real-shaped [cb9, 2279018] merge was rejected.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shSecond, $shAnchor) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shSecondTree -SourceTree $shSecondTree -SourceFollowUpValid $true)) 'Reversed [2279018, cb9] merge parent order was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shSecond) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shCheckpointTree -SourceTree $shSecondTree -SourceFollowUpValid $true)) 'Merge tree differing from the 2279018 source tree was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shSecond) -ChangedPaths ($FormalPrepareSourceHistoryCumulativePaths + 'unexpected.txt') -CurrentTree $shSecondTree -SourceTree $shSecondTree -SourceFollowUpValid $true)) 'Merge with an extra changed path beyond the nine was accepted.'
    Assert-True (-not (Test-FormalPrepareSourceHistoryMergeShape -ParentHeads @($shAnchor, $shCheckpoint) -ChangedPaths $FormalPrepareSourceHistoryCumulativePaths -CurrentTree $shCheckpointTree -SourceTree $shCheckpointTree -SourceFollowUpValid (Test-FormalPrepareSourceHistoryApprovedFollowUp -Commit $shCheckpoint))) 'Merge sourced directly from e9 (skipping follow-ups) was accepted.'

    Assert-FormalPrepareRepoState -CurrentHead $shSecond -OriginMain $shAnchor -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'sourcehistory-followup'
    Assert-ThrowsLike { Assert-FormalPrepareRepoState -CurrentHead $shSecond -OriginMain $shSecond -Staged @() -Dirty @() -FixtureMode $true -BasisKind 'sourcehistory-followup' } 'UPGRADE_PREPARE_BASIS_FAIL' 'Second-layer follow-up accepted stale origin equal to itself.'

    Write-Output 'prepare source-history second-follow-up seam: PASS chain=cb9ae02d>e9f4520>6969579>2279018 second=exact-head-parent-two-tree merge=[cb9ae02d,2279018]-nine-source-tree real-objects=checked depth=closed'
}
function Assert-BranchGuardContract {
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput 'main' -FixtureMode $false) -eq 'main') 'Live main was rejected.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareApprovedWorkingBranch -FixtureMode $false } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch main' 'Live working branch was accepted despite exact source shape.'
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareApprovedWorkingBranch -FixtureMode $true) -eq $FormalPrepareApprovedWorkingBranch) 'Fixture exact working branch was rejected.'
    # post-merge 補修分支：精確常數 allowlist，接受該 exact 名稱但仍拒絕任意 branch 與 live 模式。
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPreparePostMergeFixBranch -FixtureMode $true) -eq $FormalPreparePostMergeFixBranch) 'Fixture post-merge fix branch was rejected.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput $FormalPreparePostMergeFixBranch -FixtureMode $false } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch main' 'Live mode accepted the post-merge fix branch.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput ($FormalPreparePostMergeFixBranch + '-extra') -FixtureMode $true } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch' 'A near-miss branch name was accepted.'
    Assert-True ((Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareSourceHistoryBranch -FixtureMode $true) -eq $FormalPrepareSourceHistoryBranch) 'Fixture source-history branch was rejected.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput $FormalPrepareSourceHistoryBranch -FixtureMode $false } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch main' 'Live mode accepted the source-history branch.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput ($FormalPrepareSourceHistoryBranch + '-extra') -FixtureMode $true } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch' 'A near-miss source-history branch was accepted.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput $null -FixtureMode $false } 'UPGRADE_PREPARE_BASIS_FAIL.*detached HEAD' 'Detached HEAD was not explicitly rejected.'
    Assert-ThrowsLike { Assert-FormalPrepareMainBranch -BranchOutput 'feature/test' -FixtureMode $true } 'UPGRADE_PREPARE_BASIS_FAIL.*Expected branch' 'An arbitrary fixture branch was accepted.'
}

function Assert-CurrentHeadCheckpointBasis {
    $actualHead = (git rev-parse HEAD).Trim()
    $basisKind = Assert-FormalPrepareCheckpointBasis -CurrentHead $actualHead
    Assert-True ($basisKind -in @('sourcehistory-checkpoint', 'sourcehistory-followup', 'sourcehistory-merge', 'postmerge-anchor', 'postmerge-source-checkpoint', 'postmerge-merge', 'active-anchor', 'active-source-checkpoint', 'active-merge', 'merged-main', 'source-checkpoint', 'future-merge')) 'Current HEAD was not accepted as a current approved basis.'
    Assert-ThrowsLike { Get-GitOutput -Arguments @('laplace-sentry-invalid-smoke-command') } 'UPGRADE_GIT_FAIL.*git laplace-sentry-invalid-smoke-command.*exit=[1-9]' 'Smoke Git bridge did not preserve a readable nonzero failure.'
    Write-Output ('prepare current-head basis: PASS head=' + $actualHead + ' basis=' + $basisKind + ' checked=true')
}
function Assert-StrictTempPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $resolved = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    Assert-True ($resolved.StartsWith($TempBase + '\', [StringComparison]::OrdinalIgnoreCase)) "Path escaped system TEMP: $resolved"
}

function Remove-TestTree {
    param([Parameter(Mandatory = $true)][string]$Path)
    Assert-StrictTempPath $Path
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

function Get-Sha {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Quote-Argument {
    param([Parameter(Mandatory = $true)][string]$Value)
    return '"' + $Value.Replace('"', '\"') + '"'
}

function New-PrepareHarnessEntryScript {
    param([Parameter(Mandatory = $true)]$Case)
    $entry = Join-Path $Case.Root 'prepare-harness-entry.ps1'
    Assert-StrictTempPath $entry
    $repoLiteral = $RepoRoot.Replace("'", "''")
    $content = @"
[CmdletBinding()]
param(
    [ValidateSet('PrepareFormal')]
    [string]`$Mode = 'PrepareFormal',

    [string]`$IsolationRoot,
    [string]`$TransactionRoot,
    [string]`$FrontendTarget,
    [string]`$BackendTarget,
    [string]`$PreflightObservationPath,

    [ValidateSet('None', 'Preimage', 'Package', 'Prepare', 'Journal', 'SecondSnapshot', 'EvidenceTamper')]
    [string]`$MixedFailureInjection = 'None'
)

Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'

`$RepoRoot = '$repoLiteral'
`$PrepareScript = Join-Path `$RepoRoot 'scripts\upgrade_formal_prepare.ps1'
`$UpgradeScript = Join-Path `$RepoRoot 'scripts\upgrade.ps1'


# Fixture-only seam: production keeps its branch guard, while the isolated smoke
# child simulates only the approved working-branch observation. All HEAD, origin/main,
# status, tree, parent, path, and blob checks still delegate to the real Git CLI.
function global:git {
    param([Parameter(ValueFromRemainingArguments=`$true)][object[]]`$GitArguments)
    `$parts = @(`$GitArguments | ForEach-Object { [string]`$_ })
    if (`$parts.Count -eq 5 -and `$parts[0] -eq '-C' -and `$parts[1] -eq `$RepoRoot -and `$parts[2] -eq 'status' -and `$parts[3] -eq '--porcelain=v1' -and `$parts[4] -eq '--untracked-files=all') {
        # The parent smoke already proves the exact dirty-path basis matrix. The
        # isolated child exercises post-basis Prepare behavior against fixture
        # targets, so expose the ruled follow-up as clean without changing the
        # production gate or hiding any other Git observation.
        `$global:LASTEXITCODE = 0
        return
    }
    if (`$parts.Count -eq 4 -and `$parts[0] -eq '-C' -and `$parts[1] -eq `$RepoRoot -and `$parts[2] -eq 'branch' -and `$parts[3] -eq '--show-current') {
        # 依實際 HEAD 落在哪條線回報對應的 approved working branch：
        # active 線回 active branch，舊鏈回舊 branch。production 的 branch guard 不受影響。
        # 內部探測會覆寫 LASTEXITCODE，故一律在回傳前重設為 0。
        `$observedHead = (& git.exe -C `$RepoRoot rev-parse HEAD 2>`$null | Select-Object -First 1)
        `$observedHead = if (`$observedHead) { ([string]`$observedHead).Trim() } else { '' }
        `$observedParents = @()
        if (`$observedHead) {
            `$rl = (& git.exe -C `$RepoRoot rev-list --parents -n1 `$observedHead 2>`$null | Select-Object -First 1)
            if (`$rl) { `$observedParents = @(([string]`$rl).Trim() -split '\s+' | Select-Object -Skip 1) }
        }
        # source-history 線最具體，必須先判；follow-up 的 sole parent 是 e9，精確第二層為 2279018。
        `$resolvedBranch = if (`$observedHead -eq `$FormalPrepareSourceHistoryCheckpointHead -or
            `$observedHead -eq `$FormalPrepareSourceHistorySecondFollowUpHead -or
            (`$observedParents.Count -ge 1 -and `$observedParents[0] -eq `$FormalPrepareSourceHistoryCheckpointHead)) {
            `$FormalPrepareSourceHistoryBranch
        }
        # post-merge 線必須先於 active 線判：其 anchor 的 parent[0] 正好是 active anchor，
        # 若先判 active 線會把 post-merge 形狀誤配成 active branch。
        elseif (`$observedHead -eq `$FormalPreparePostMergeAnchorHead -or
            (`$observedParents.Count -ge 1 -and `$observedParents[0] -eq `$FormalPreparePostMergeAnchorHead)) {
            `$FormalPreparePostMergeFixBranch
        }
        elseif (`$observedHead -eq `$FormalPrepareActiveAnchorHead -or
            (`$observedParents.Count -ge 1 -and `$observedParents[0] -eq `$FormalPrepareActiveAnchorHead)) {
            `$FormalPrepareActiveWorkingBranch
        }
        else {
            `$FormalPrepareApprovedWorkingBranch
        }
        `$global:LASTEXITCODE = 0
        `$resolvedBranch
        return
    }
    & git.exe @parts
}
# Import the shared formal prepare constants from the production helper, then
# publish them to this child process so helper functions invoked through
# upgrade.ps1 do not depend on a second target truth in the smoke test.
. `$PrepareScript
foreach (`$variable in @(Get-Variable -Name 'FormalPrepare*','FormalUpgradeTargetCommit' -ErrorAction SilentlyContinue)) {
    Set-Variable -Scope Global -Name `$variable.Name -Value `$variable.Value
}

`$invokeParams = @{
    Mode = `$Mode
    IsolationRoot = `$IsolationRoot
    TransactionRoot = `$TransactionRoot
    FrontendTarget = `$FrontendTarget
    BackendTarget = `$BackendTarget
    PreflightObservationPath = `$PreflightObservationPath
    MixedFailureInjection = `$MixedFailureInjection
}
& `$UpgradeScript @invokeParams
exit `$LASTEXITCODE
"@
    $content | Set-Content -LiteralPath $entry -Encoding UTF8
    return $entry
}

function Get-ExpectedManagedPaths {
    $specs = @($FrontendAllowlist | ForEach-Object { 'Frontend/' + $_ }) + @($BackendAllowlist | ForEach-Object { 'Backend/' + $_ })
    $paths = @(& git -C $RepoRoot ls-tree -r --name-only $TargetCommit -- @specs)
    Assert-True ($LASTEXITCODE -eq 0) 'Unable to enumerate target package paths.'
    return @($paths | Where-Object { $_ -and $_ -notmatch '(^|/)(__pycache__|\.venv)(/|$)' -and $_ -notmatch '\.pyc$' } | Sort-Object -Unique)
}

function Export-CommitTree {
    param([string]$Commit, [string[]]$PathSpecs, [string]$Destination, [string]$WorkRoot)
    New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null
    $archive = Join-Path $WorkRoot 'tree.zip'
    & git -C $RepoRoot archive --format=zip "--output=$archive" $Commit -- @PathSpecs
    Assert-True ($LASTEXITCODE -eq 0) "git archive failed for $Commit."
    Expand-Archive -LiteralPath $archive -DestinationPath $Destination -Force
    Remove-Item -LiteralPath $archive -Force
}

function Initialize-PrepareTemplate {
    $build = Join-Path $TemplateRoot 'fixture-build'
    $tree = Join-Path $build 'source'
    $oldTree = Join-Path $build 'old-adapter'
    New-Item -ItemType Directory -Path $TemplateRoot -Force | Out-Null
    $specs = @($FrontendAllowlist | ForEach-Object { 'Frontend/' + $_ }) + @($BackendAllowlist | ForEach-Object { 'Backend/' + $_ })
    Export-CommitTree -Commit $SourceCommit -PathSpecs $specs -Destination $tree -WorkRoot (Join-Path $build 'source-archive')
    Export-CommitTree -Commit $AdapterCommit -PathSpecs @('Frontend/src/backend/adapter.py') -Destination $oldTree -WorkRoot (Join-Path $build 'old-archive')
    $frontend = Join-Path $TemplateRoot 'frontend-target'
    $backend = Join-Path $TemplateRoot 'backend-target'
    Move-Item -LiteralPath (Join-Path $tree 'Frontend') -Destination $frontend
    Move-Item -LiteralPath (Join-Path $tree 'Backend') -Destination $backend
    Copy-Item -LiteralPath (Join-Path $oldTree 'Frontend\src\backend\adapter.py') -Destination (Join-Path $frontend 'src\backend\adapter.py') -Force
    Assert-True ((Get-GitOutput -Arguments @('hash-object', '--', (Join-Path $frontend 'src\tray\tray_app.py')) | Select-Object -First 1).Trim() -eq $ExpectedSourceTrayBlob) 'Prepare template tray is not the ruled source-baseline blob.'
    Assert-True ((Get-GitOutput -Arguments @('hash-object', '--', (Join-Path $frontend 'src\backend\adapter.py')) | Select-Object -First 1).Trim() -eq $ExpectedAdapterBlob) 'Prepare template adapter is not the ruled override blob.'
    Remove-TestTree $build
    New-Item -ItemType Directory -Path (Join-Path $backend 'data') -Force | Out-Null
    "[General]`r`neye_size=480" | Set-Content -LiteralPath (Join-Path $frontend 'sentry_config.ini') -Encoding UTF8
    '[{"uuid":"fixture-project","name":"must-survive","path":"C:\\fixture-project","output_file":["C:\\fixture-project\\README.md"],"target_files":["C:\\fixture-project\\README.md"],"ignore_patterns":[]}]' | Set-Content -LiteralPath (Join-Path $backend 'data\projects.json') -Encoding UTF8
    $SourceMarker | Set-Content -LiteralPath (Join-Path $frontend 'version.txt') -Encoding ASCII -NoNewline
    $SourceMarker | Set-Content -LiteralPath (Join-Path $backend 'version.txt') -Encoding ASCII -NoNewline
    $observation = Join-Path $TemplateRoot 'observation.json'
    [ordered]@{
        source_dirty = $false
        tracked_deletions = @()
        requirements_changes = @()
        force_non_ancestor = $false
        protected_unreadable = @()
        ambiguous_runtime = @()
        lock_exists = $false
        ui = @()
        daemon = @()
        workers = @()
        registry = @([ordered]@{ pid = 114348; uuid = 'fixture-stale'; proc_exists = $false; owned = $false; uuid_matches = $false; ambiguous = $false })
        transaction_acl_ok = $true
        transaction_owner_ok = $true
        free_bytes = [int64](4GB)
        fixture_backend_mode = '755'
        fixture_backend_uid = 1000
        fixture_backend_gid = 1000
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $observation -Encoding UTF8
    foreach ($file in @(Get-ChildItem -LiteralPath $frontend, $backend -Recurse -File -Force)) { [IO.File]::SetLastWriteTimeUtc($file.FullName, $FixedTime) }
    [IO.File]::SetLastWriteTimeUtc($observation, $FixedTime)
}

function New-PrepareCase {
    param([Parameter(Mandatory = $true)][string]$Name)
    $root = Join-Path $SuiteRoot $Name
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $TemplateRoot 'frontend-target') -Destination (Join-Path $root 'frontend-target') -Recurse
    Copy-Item -LiteralPath (Join-Path $TemplateRoot 'backend-target') -Destination (Join-Path $root 'backend-target') -Recurse
    Copy-Item -LiteralPath (Join-Path $TemplateRoot 'observation.json') -Destination (Join-Path $root 'observation.json')
    $frontend = Join-Path $root 'frontend-target'
    $backend = Join-Path $root 'backend-target'
    $observation = Join-Path $root 'observation.json'
    $case = [pscustomobject]@{
        Name = $Name
        Root = $root
        Frontend = $frontend
        Backend = $backend
        Transactions = Join-Path $root 'transactions'
        Observation = $observation
        Adapter = Join-Path $frontend 'src\backend\adapter.py'
        Tray = Join-Path $frontend 'src\tray\tray_app.py'
        FrontendMarker = Join-Path $frontend 'version.txt'
        BackendMarker = Join-Path $backend 'version.txt'
        Config = Join-Path $frontend 'sentry_config.ini'
        Projects = Join-Path $backend 'data\projects.json'
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $frontend, $backend -Recurse -File -Force)) { [IO.File]::SetLastWriteTimeUtc($file.FullName, $FixedTime) }
    [IO.File]::SetLastWriteTimeUtc($observation, $FixedTime)
    return $case
}

function Write-CaseObservation {
    param([Parameter(Mandatory = $true)]$Case, [Parameter(Mandatory = $true)]$Observation)
    $Observation | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Case.Observation -Encoding UTF8
    [IO.File]::SetLastWriteTimeUtc($Case.Observation, $FixedTime)
}

function Get-CaseTargetCanonical {
    param([Parameter(Mandatory = $true)]$Case)
    $lines = @()
    foreach ($gitPath in Get-ExpectedManagedPaths) {
        $side = if ($gitPath.StartsWith('Frontend/')) { 'Frontend' } else { 'Backend' }
        $relative = $gitPath.Substring($side.Length + 1)
        $root = if ($side -eq 'Frontend') { $Case.Frontend } else { $Case.Backend }
        $path = Join-Path $root $relative.Replace('/', '\')
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $item = Get-Item -LiteralPath $path -Force
            $lines += "$gitPath|1|$($item.Length)|$($item.LastWriteTimeUtc.ToString('o'))|$(Get-Sha $path)"
        }
        else { $lines += "$gitPath|0|-|-|-" }
    }
    foreach ($spec in @(
        @('Frontend/version.txt', $Case.FrontendMarker), @('Backend/version.txt', $Case.BackendMarker),
        @('Frontend/sentry_config.ini', $Case.Config), @('Backend/data/projects.json', $Case.Projects)
    )) {
        $item = Get-Item -LiteralPath $spec[1] -Force
        $lines += "$($spec[0])|1|$($item.Length)|$($item.LastWriteTimeUtc.ToString('o'))|$(Get-Sha $spec[1])"
    }
    return @($lines | Sort-Object) -join "`n"
}

function Get-TreeCanonical {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 'ABSENT' }
    $lines = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force | Sort-Object FullName)) {
        $relative = $file.FullName.Substring($Path.Length).TrimStart('\').Replace('\', '/')
        $lines += "$relative|$($file.Length)|$($file.LastWriteTimeUtc.ToString('o'))|$(Get-Sha $file.FullName)"
    }
    return @($lines) -join "`n"
}

function Get-FormalBoundaryCanonical {
    $parts = @()
    foreach ($gitPath in Get-ExpectedManagedPaths) {
        $side = if ($gitPath.StartsWith('Frontend/')) { 'Frontend' } else { 'Backend' }
        $relative = $gitPath.Substring($side.Length + 1)
        $root = if ($side -eq 'Frontend') { $FormalFrontend } else { $FormalBackend }
        $path = Join-Path $root $relative.Replace('/', '\')
        try {
            if ($side -eq 'Backend') {
                $linuxPath = '/home/serpal/.laplace_sentry_backend/' + $relative
                & wsl.exe -d Ubuntu -- test -f $linuxPath
                if ($LASTEXITCODE -eq 0) {
                    $stat = @(& wsl.exe -d Ubuntu -- stat -c '%s' -- $linuxPath)
                    $hash = @(& wsl.exe -d Ubuntu -- sha256sum -- $linuxPath)
                    Assert-True ($LASTEXITCODE -eq 0 -and $stat.Count -eq 1 -and $hash.Count -eq 1) "Unable to hash formal backend path: $linuxPath"
                    $parts += "$gitPath|1|$($stat[0].Trim())|$((($hash[0] -split '\s+')[0]).ToUpperInvariant())"
                }
                else { $parts += "$gitPath|0|-|-" }
            }
            elseif (Test-Path -LiteralPath $path -PathType Leaf) {
                $item = Get-Item -LiteralPath $path -Force
                $parts += "$gitPath|1|$($item.Length)|$(Get-Sha $path)"
            }
            else { $parts += "$gitPath|0|-|-" }
        }
        catch { throw "Formal boundary read failed for $gitPath at $path`: $($_.Exception.Message)" }
    }
    foreach ($spec in @(
        @('Frontend/version.txt', (Join-Path $FormalFrontend 'version.txt')),
        @('Frontend/sentry_config.ini', (Join-Path $FormalFrontend 'sentry_config.ini')),
        @('Backend/version.txt', '/home/serpal/.laplace_sentry_backend/version.txt'),
        @('Backend/data/projects.json', '/home/serpal/.laplace_sentry_backend/data/projects.json')
    )) {
        if ($spec[0].StartsWith('Backend/')) {
            & wsl.exe -d Ubuntu -- test -f $spec[1]
            if ($LASTEXITCODE -eq 0) {
                $stat = @(& wsl.exe -d Ubuntu -- stat -c '%s' -- $spec[1])
                $hash = @(& wsl.exe -d Ubuntu -- sha256sum -- $spec[1])
                Assert-True ($LASTEXITCODE -eq 0 -and $stat.Count -eq 1 -and $hash.Count -eq 1) "Unable to hash formal backend protected path: $($spec[1])"
                $parts += "$($spec[0])|1|$($stat[0].Trim())|$((($hash[0] -split '\s+')[0]).ToUpperInvariant())"
            }
            else { $parts += "$($spec[0])|0|-|-" }
        }
        elseif (Test-Path -LiteralPath $spec[1] -PathType Leaf) {
            $item = Get-Item -LiteralPath $spec[1] -Force
            $parts += "$($spec[0])|1|$($item.Length)|$(Get-Sha $spec[1])"
        }
        else { $parts += "$($spec[0])|0|-|-" }
    }
    $parts += "formal-transactions|$(Get-TreeCanonical $FormalTransactions)"
    return @($parts | Sort-Object) -join "`n"
}

function Stop-PrepareChildProcess {
    param([Parameter(Mandatory = $true)][Diagnostics.Process]$Process)

    # 防止 timeout 後只殺 parent、把 child Git 或 host process 留給下一個 case。
    $childIds = @()
    try {
        $childIds = @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.ParentProcessId -eq $Process.Id } |
            Select-Object -ExpandProperty ProcessId)
    }
    catch {}
    foreach ($childId in $childIds) {
        Stop-Process -Id $childId -Force -ErrorAction SilentlyContinue
    }
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PrepareProcess {
    param(
        [Parameter(Mandatory = $true)]$Case,
        [string]$Injection = 'None',
        [string]$Frontend = $Case.Frontend,
        [string]$Backend = $Case.Backend,
        [string]$Transactions = $Case.Transactions,
        [string]$Observation = $Case.Observation,
        [string]$IsolationRoot = $Case.Root,
        [int]$TimeoutMilliseconds = 60000
    )
    $harnessEntry = New-PrepareHarnessEntryScript -Case $Case
    $arguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote-Argument $harnessEntry),
        '-Mode', 'PrepareFormal',
        '-IsolationRoot', (Quote-Argument $IsolationRoot),
        '-TransactionRoot', (Quote-Argument $Transactions),
        '-FrontendTarget', (Quote-Argument $Frontend),
        '-BackendTarget', (Quote-Argument $Backend),
        '-PreflightObservationPath', (Quote-Argument $Observation),
        '-MixedFailureInjection', $Injection
    ) -join ' '
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'powershell.exe'
    $startInfo.Arguments = $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMilliseconds)) {
        $stdoutDone = $stdoutTask.IsCompleted
        $stderrDone = $stderrTask.IsCompleted
        Stop-PrepareChildProcess -Process $process
        throw "[PREPARE_CHILD_TIMEOUT] case=$($Case.Name) timeout_ms=$TimeoutMilliseconds pid=$($process.Id) command=$($startInfo.FileName) stdout_done=$stdoutDone stderr_done=$stderrDone"
    }
    $process.WaitForExit()
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $json = $null
    if (-not [string]::IsNullOrWhiteSpace($stdout)) {
        try { $json = $stdout.Trim() | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "[$($Case.Name)] stdout was not one JSON document. stdout=$stdout stderr=$stderr" }
    }
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Json = $json; Stdout = $stdout; Stderr = $stderr }
}

function Assert-NoTransactionDirectory {
    param([Parameter(Mandatory = $true)]$Case)
    $count = if (Test-Path -LiteralPath $Case.Transactions) { @(Get-ChildItem -LiteralPath $Case.Transactions -Directory -Force).Count } else { 0 }
    Assert-True ($count -eq 0) "[$($Case.Name)] rejection created a transaction directory."
}

function Assert-RejectedBeforeTransaction {
    param(
        [string]$Name,
        [scriptblock]$Mutate,
        [hashtable]$InvokeOverrides = @{},
        [string]$ExpectedCompatibilityStatus = ''
    )
    Invoke-SmokeCase $Name {
        $case = New-PrepareCase $Name
        $observation = Get-Content -LiteralPath $case.Observation -Raw -Encoding UTF8 | ConvertFrom-Json
        & $Mutate $case $observation
        Write-CaseObservation -Case $case -Observation $observation
        $before = Get-CaseTargetCanonical $case
        $parameters = @{ Case = $case }
        foreach ($key in $InvokeOverrides.Keys) { $parameters[$key] = $InvokeOverrides[$key] }
        $result = Invoke-PrepareProcess @parameters
        Assert-True ($result.ExitCode -eq 6) "[$Name] expected exit 6. stderr=$($result.Stderr)"
        Assert-True ($result.Json.result -eq 'failed' -and $result.Json.state -eq 'rejected') "[$Name] pre-transaction result was not an explicit rejection."
        Assert-True ($result.Json.failure_phase -eq 'before_transaction' -and -not $result.Json.transaction_id -and -not $result.Json.transaction_root) "[$Name] rejection exposed the wrong transaction phase."
        if ($ExpectedCompatibilityStatus) {
            Assert-True ($null -ne $result.Json.compatibility) "[$Name] compatibility receipt was missing. stdout=$($result.Stdout) stderr=$($result.Stderr)"
            Assert-True ($result.Json.compatibility.status -eq $ExpectedCompatibilityStatus) "[$Name] compatibility status was not $ExpectedCompatibilityStatus."
            Assert-True ([bool]$result.Json.compatibility.read_only) "[$Name] compatibility result was not read-only."
        }
        Assert-NoTransactionDirectory $case
        Assert-True ((Get-CaseTargetCanonical $case) -ceq $before) "[$Name] changed fixture targets."
    }
}

function Assert-CompatibilityCase {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Mutate,
        [Parameter(Mandatory = $true)][string]$ExpectedOverall,
        [Parameter(Mandatory = $true)][string]$ExpectedProjects,
        [Parameter(Mandatory = $true)][string]$ExpectedConfig
    )
    Invoke-SmokeCase $Name {
        $case = New-PrepareCase $Name
        & $Mutate $case
        $before = (Get-TreeCanonical $case.Frontend) + "`n---backend---`n" + (Get-TreeCanonical $case.Backend)
        $result = Get-FormalPrepareCompatibilityReport -Inputs ([pscustomobject]@{ FrontendTarget = $case.Frontend; BackendTarget = $case.Backend })
        $after = (Get-TreeCanonical $case.Frontend) + "`n---backend---`n" + (Get-TreeCanonical $case.Backend)
        $projects = @($result.files | Where-Object { $_.data_id -eq 'Backend/data/projects.json' })[0]
        $config = @($result.files | Where-Object { $_.data_id -eq 'Frontend/sentry_config.ini' })[0]
        Assert-True ($result.schema -eq 'laplace-compatibility-preflight-v1' -and [bool]$result.read_only) "[$Name] compatibility result contract is wrong."
        Assert-True ($result.status -eq $ExpectedOverall) "[$Name] overall status expected=$ExpectedOverall actual=$($result.status)."
        Assert-True ($projects.status -eq $ExpectedProjects) "[$Name] projects status expected=$ExpectedProjects actual=$($projects.status)."
        Assert-True ($config.status -eq $ExpectedConfig) "[$Name] config status expected=$ExpectedConfig actual=$($config.status)."
        Assert-True ($after -ceq $before) "[$Name] compatibility validator changed protected fixture data."
        Assert-NoTransactionDirectory $case
    }
}



function Assert-InvalidatedZeroWrites {
    param([string]$Name, [string]$Injection)
    Invoke-SmokeCase $Name {
        $case = New-PrepareCase $Name
        $before = Get-CaseTargetCanonical $case
        $result = Invoke-PrepareProcess -Case $case -Injection $Injection
        Assert-True ($result.ExitCode -eq 6) "[$Name] expected exit 6 for $Injection. stderr=$($result.Stderr)"
        Assert-True ((Get-CaseTargetCanonical $case) -ceq $before) "[$Name] changed fixture targets."
        $journals = @(Get-ChildItem -LiteralPath $case.Transactions -Recurse -File -Filter 'transaction-journal.json')
        Assert-True ($journals.Count -eq 1) "[$Name] did not preserve one journal."
        $journal = Get-Content -LiteralPath $journals[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-True ($journal.state -eq 'prepare_invalidated') "[$Name] state was not prepare_invalidated."
        Assert-True ($result.Json.state -eq $journal.state -and $result.Json.result -eq $journal.result) "[$Name] stdout state/result diverged from journal."
        Assert-True ($result.Json.failure_phase -eq 'after_transaction' -and $result.Json.failure_phase -eq $journal.failure_phase) "[$Name] stdout did not identify an after-transaction failure."
        Assert-True ($result.Json.transaction_id -eq $journal.transaction_id -and $result.Json.transaction_root -eq $journal.transaction_root) "[$Name] stdout transaction identity diverged from journal."
        Assert-True ($result.Json.error -eq $journal.error) "[$Name] stdout error diverged from journal."
        Assert-True ([int]$journal.formal_target_write_count -eq 0) "[$Name] formal write count was not zero."
    }
}



try {
    Write-Output "upgrade formal prepare smoke: SELECTED groups=$($SelectedGroups -join ',')"
    Assert-CheckpointBasisContract
    Assert-BranchGuardContract
    # 真實 HEAD 是所有 selector 的共同安全前置；不得只在 basis-only 的提前退出分支中執行。
    Assert-CurrentHeadCheckpointBasis
    # `all` 會讓 Test-SmokeGroup 對每組回傳 true；只有明確單選 basis-only 才可提前退出。
    if ($SelectedGroups.Count -eq 1 -and $SelectedGroups -contains 'basis-only') {
        $actualHead = (git rev-parse HEAD).Trim()
        Write-Output "prepare basis-only: PASS head=$actualHead temp_fixture=false wsl_metadata=false"
        exit 0
    }
    Assert-StrictTempPath $SuiteRoot
    Assert-StrictTempPath $OutsideRoot
    New-Item -ItemType Directory -Path $SuiteRoot, $OutsideRoot -Force | Out-Null
    Initialize-PrepareTemplate

    # 先單獨驗證 literal argv seam，避免正式邊界大量唯讀 WSL fingerprint 呼叫掩蓋此契約的原始結果。
    Invoke-SmokeGroup 'metadata' { Assert-ProductionWslMetadataSeam }

    Invoke-SmokeGroup 'compatibility' {
        Assert-CompatibilityCase 'compat-current' { param($c) } 'compatible' 'compatible' 'compatible'
        Assert-CompatibilityCase 'compat-legacy' {
            param($c)
            '[{"uuid":"legacy-project","name":"legacy","root_path":"C:\\legacy","output_file":"C:\\legacy\\README.md","target_files":["C:\\legacy\\README.md"]}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } 'migration-required' 'migration-required' 'compatible'
        Assert-CompatibilityCase 'compat-missing-field' {
            param($c)
            '[{"uuid":"missing-targets","name":"missing-targets","path":"C:\\missing-targets","output_file":["C:\\missing-targets\\README.md"]}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } 'migration-required' 'migration-required' 'compatible'
        Assert-CompatibilityCase 'compat-unknown-field' {
            param($c)
            '[{"uuid":"future-project","name":"future","path":"C:\\future","output_file":["C:\\future\\README.md"],"target_files":["C:\\future\\README.md"],"future_optional":{"enabled":true}}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } 'compatible' 'compatible' 'compatible'
        Assert-CompatibilityCase 'compat-wrong-type' {
            param($c)
            '[{"uuid":"wrong-type","name":"wrong-type","path":"C:\\wrong-type","output_file":[42],"target_files":["C:\\wrong-type\\README.md"]}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } 'unsupported' 'unsupported' 'compatible'
        Assert-CompatibilityCase 'compat-ini-missing-key' {
            param($c)
            "[General]`r`neye_size=480" | Set-Content -LiteralPath $c.Config -Encoding UTF8
        } 'compatible' 'compatible' 'compatible'
        Assert-CompatibilityCase 'compat-ini-unknown-key' {
            param($c)
            "[General]`r`neye_size=480`r`nfuture_optional=true" | Set-Content -LiteralPath $c.Config -Encoding UTF8
        } 'compatible' 'compatible' 'compatible'
        Assert-CompatibilityCase 'compat-ini-wrong-value' {
            param($c)
            "[General]`r`neye_size=not-a-number" | Set-Content -LiteralPath $c.Config -Encoding UTF8
        } 'unsupported' 'compatible' 'unsupported'
        Assert-CompatibilityCase 'compat-unreadable' {
            param($c)
            '{not-json' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } 'unreadable' 'unreadable' 'compatible'

        Assert-RejectedBeforeTransaction 'compat-legacy-rejection' {
            param($c, $o)
            '[{"uuid":"legacy-project","name":"legacy","root_path":"C:\\legacy","output_file":"C:\\legacy\\README.md","target_files":["C:\\legacy\\README.md"]}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } -ExpectedCompatibilityStatus 'migration-required'
        Assert-RejectedBeforeTransaction 'compat-wrong-type-rejection' {
            param($c, $o)
            '[{"uuid":"wrong-type","name":"wrong-type","path":"C:\\wrong-type","output_file":[42],"target_files":["C:\\wrong-type\\README.md"]}]' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } -ExpectedCompatibilityStatus 'unsupported'
        Assert-RejectedBeforeTransaction 'compat-unreadable-rejection' {
            param($c, $o)
            '{not-json' | Set-Content -LiteralPath $c.Projects -Encoding UTF8
        } -ExpectedCompatibilityStatus 'unreadable'
    }

    if (Test-SmokeGroup 'formal-boundary') {
        $script:FormalBefore = @(Get-FormalBoundaryCanonical) -join "`n"
    }

    Invoke-SmokeGroup 'success' {
        Invoke-SmokeCase 'success-and-rerun' {
            $success = New-PrepareCase 'success-and-rerun'
            $targetBefore = Get-CaseTargetCanonical $success
            $prepared = Invoke-PrepareProcess -Case $success
            Assert-True ($prepared.ExitCode -eq 0 -and $prepared.Json.result -eq 'prepared') "Success prepare failed. stderr=$($prepared.Stderr)"
            Assert-True ($prepared.Json.state -eq 'prepared_pending_apply' -and [int]$prepared.Json.formal_target_write_count -eq 0) 'Success state/write count mismatch.'
            Assert-True ($prepared.Json.compatibility.status -eq 'compatible' -and [bool]$prepared.Json.compatibility.read_only) 'Success output omitted the compatible read-only receipt.'
            Assert-True ((Get-CaseTargetCanonical $success) -ceq $targetBefore) 'Success prepare changed fixture targets.'
            $transactionDirs = @(Get-ChildItem -LiteralPath $success.Transactions -Directory -Force)
            Assert-True ($transactionDirs.Count -eq 1) 'Success did not create exactly one transaction.'
            $journal = Get-Content -LiteralPath (Join-Path $transactionDirs[0].FullName 'transaction-journal.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $sourceManifest = Get-Content -LiteralPath $journal.manifests.source.path -Raw -Encoding UTF8 | ConvertFrom-Json
            $preimageManifest = Get-Content -LiteralPath $journal.manifests.preimage.path -Raw -Encoding UTF8 | ConvertFrom-Json
            $packageManifest = Get-Content -LiteralPath $journal.manifests.package.path -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-True ($journal.schema -eq 'laplace-formal-prepare-v1') 'Journal schema mismatch.'
            Assert-True ($journal.compatibility.schema -eq 'laplace-compatibility-preflight-v1' -and $journal.compatibility.status -eq 'compatible' -and [bool]$journal.compatibility.read_only) 'Journal did not seal the compatible read-only receipt.'
            Assert-True ($journal.target_commit -eq $TargetCommit) 'Prepare journal target_commit did not use the shared formal target.'
            $packageMarkers = @($packageManifest.records | Where-Object { $_.key -in @('Backend/version.txt', 'Frontend/version.txt') })
            Assert-True ($packageMarkers.Count -eq 2) 'Package manifest must contain both version marker records.'
            foreach ($marker in $packageMarkers) {
                Assert-True (((Get-Content -LiteralPath $marker.artifact_path -Raw -Encoding UTF8).Trim()) -ceq $TargetShort) "Package marker $($marker.key) did not use the shared formal target short hash."
            }
            Assert-True (@($sourceManifest.records).Count -eq 31) 'Source manifest must contain 30 target records plus runtime observation.'
            Assert-True (@($preimageManifest.records).Count -eq 30) 'Preimage manifest must contain 30 records.'
            Assert-True (@($packageManifest.records).Count -eq 28) 'Package manifest must contain 26 files and two markers.'
            $trayPackage = @($packageManifest.records | Where-Object { $_.key -eq 'Frontend/src/tray/tray_app.py' })[0]
            $expectedTrayBlob = (Get-GitOutput -Arguments @('rev-parse', "$TargetCommit`:Frontend/src/tray/tray_app.py") | Select-Object -First 1).Trim()
            Assert-True ($expectedTrayBlob -eq $ExpectedTargetTrayBlob -and $trayPackage.git_blob -eq $ExpectedTargetTrayBlob) 'Package tray payload did not bind to the ruled target blob.'
            $frontendMetadata = @($sourceManifest.records | Where-Object { $_.key -eq 'Frontend/src/tray/tray_app.py' })[0]
            Assert-True ((Get-GitOutput -Arguments @('hash-object', '--', $frontendMetadata.source_path) | Select-Object -First 1).Trim() -eq $ExpectedSourceTrayBlob) 'Source manifest tray did not bind to the ruled source-baseline blob.'
            $backendMetadata = @($sourceManifest.records | Where-Object { $_.key -eq 'Backend/src/core/daemon.py' })[0]
            Assert-True ($frontendMetadata.attributes -and $frontendMetadata.sddl) 'Frontend attributes/SDDL were not sealed.'
            Assert-True ($backendMetadata.posix_mode -eq '755' -and $backendMetadata.uid -eq 1000 -and $backendMetadata.gid -eq 1000) 'Backend POSIX metadata was not sealed.'
            $runtimeEvidence = @($sourceManifest.records | Where-Object { $_.key -eq 'Runtime/observation.json' })[0]
            Assert-True ($runtimeEvidence.sha256 -and $runtimeEvidence.observation.registry.Count -eq 1) 'Runtime/registry observation was not sealed.'
            Assert-True (@($journal.warnings | Where-Object { $_.tag -eq '[UPGRADE_REGISTRY_STALE]' }).Count -eq 1) 'Stale registry warning was not preserved.'
            Assert-True (@(Get-ChildItem -LiteralPath $success.Frontend, $success.Backend -Recurse -File -Filter '*.tmp').Count -eq 0) 'Adjacent target temp file exists.'
            $transactionBeforeRerun = Get-TreeCanonical $success.Transactions
            $already = Invoke-PrepareProcess -Case $success
            Assert-True ($already.ExitCode -eq 0 -and $already.Json.result -eq 'already_prepared') 'Identical rerun was not already_prepared.'
            Assert-True ((Get-TreeCanonical $success.Transactions) -ceq $transactionBeforeRerun) 'already_prepared changed transaction evidence.'
        }
    }

    Invoke-SmokeGroup 'runtime-rejection' {
        Assert-RejectedBeforeTransaction 'active-lock' { param($c, $o) $o.lock_exists = $true }
        Assert-RejectedBeforeTransaction 'owned-ui' { param($c, $o) $o.ui = @([pscustomobject]@{ pid = 1; owned = $true; ambiguous = $false }) }
        Assert-RejectedBeforeTransaction 'owned-daemon' { param($c, $o) $o.daemon = @([pscustomobject]@{ pid = 2; owned = $true; ambiguous = $false }) }
        Assert-RejectedBeforeTransaction 'owned-worker' { param($c, $o) $o.workers = @([pscustomobject]@{ pid = 3; owned = $true; registered = $true; ambiguous = $false }) }
        Assert-RejectedBeforeTransaction 'ambiguous-runtime' { param($c, $o) $o.registry = @([pscustomobject]@{ pid = 4; proc_exists = $true; owned = $false; uuid_matches = $false; ambiguous = $true }) }
    }

    Invoke-SmokeGroup 'acl-rejection' {
        Assert-RejectedBeforeTransaction 'acl-reject' { param($c, $o) $o.transaction_acl_ok = $false }
        Assert-RejectedBeforeTransaction 'owner-reject' { param($c, $o) $o.transaction_owner_ok = $false }
        Assert-RejectedBeforeTransaction 'space-reject' { param($c, $o) $o.free_bytes = 1 }
    }

    Invoke-SmokeGroup 'source-rejection' {
        Assert-RejectedBeforeTransaction 'adapter-drift' { param($c, $o) 'drift' | Add-Content -LiteralPath $c.Adapter -Encoding UTF8 }
        Assert-RejectedBeforeTransaction 'tray-drift' { param($c, $o) 'drift' | Add-Content -LiteralPath $c.Tray -Encoding UTF8 }
        Assert-RejectedBeforeTransaction 'marker-drift' { param($c, $o) 'wrong' | Set-Content -LiteralPath $c.BackendMarker -Encoding ASCII -NoNewline }
    }

    Invoke-SmokeGroup 'transaction-boundary' {
        Invoke-SmokeCase 'transaction-overlap' {
            $overlap = New-PrepareCase 'transaction-overlap'
            $overlapResult = Invoke-PrepareProcess -Case $overlap -Transactions (Join-Path $overlap.Frontend 'transactions')
            Assert-True ($overlapResult.ExitCode -eq 6) 'Target/transaction overlap was not rejected.'
            Assert-NoTransactionDirectory $overlap
        }

        Invoke-SmokeCase 'transaction-unc' {
            $unc = New-PrepareCase 'transaction-unc'
            $uncResult = Invoke-PrepareProcess -Case $unc -Transactions '\\invalid-host\share\transactions'
            Assert-True ($uncResult.ExitCode -eq 6) 'UNC transaction root was not rejected.'
            Assert-NoTransactionDirectory $unc
        }

        Invoke-SmokeCase 'transaction-reparse' {
            $reparse = New-PrepareCase 'transaction-reparse'
            $script:JunctionPath = Join-Path $reparse.Root 'transactions-junction'
            New-Item -ItemType Junction -Path $script:JunctionPath -Target $OutsideRoot | Out-Null
            $reparseResult = Invoke-PrepareProcess -Case $reparse -Transactions $script:JunctionPath
            Assert-True ($reparseResult.ExitCode -eq 6) 'Reparse transaction root was not rejected.'
            Assert-True (@(Get-ChildItem -LiteralPath $OutsideRoot -Force).Count -eq 0) 'Reparse rejection wrote through the junction.'
        }
    }

    Invoke-SmokeGroup 'failure-injection' {
        foreach ($injection in @('Preimage', 'Package', 'Prepare', 'Journal', 'SecondSnapshot', 'EvidenceTamper')) {
            Assert-InvalidatedZeroWrites -Name ('inject-' + $injection.ToLowerInvariant()) -Injection $injection
        }
    }

    Invoke-SmokeGroup 'reentry-cleanup' {
        Invoke-SmokeCase 'incomplete-rerun' {
            $incomplete = New-PrepareCase 'incomplete-rerun'
            $firstIncomplete = Invoke-PrepareProcess -Case $incomplete -Injection Prepare
            Assert-True ($firstIncomplete.ExitCode -eq 6) 'Injected incomplete prepare did not fail.'
            $countBeforeIncompleteRerun = @(Get-ChildItem -LiteralPath $incomplete.Transactions -Directory -Force).Count
            $secondIncomplete = Invoke-PrepareProcess -Case $incomplete
            Assert-True ($secondIncomplete.ExitCode -eq 6 -and $secondIncomplete.Stderr -match 'UPGRADE_PREPARE_RECOVERY_REQUIRED') 'Incomplete transaction did not hard-block reentry.'
            Assert-True (@(Get-ChildItem -LiteralPath $incomplete.Transactions -Directory -Force).Count -eq $countBeforeIncompleteRerun) 'Incomplete reentry created another transaction.'
        }

        Invoke-SmokeCase 'evidence-tamper-rerun' {
            $tamper = New-PrepareCase 'evidence-tamper-rerun'
            $tamperPrepared = Invoke-PrepareProcess -Case $tamper
            Assert-True ($tamperPrepared.ExitCode -eq 0) 'Tamper setup prepare failed.'
            $tamperJournal = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $tamper.Transactions -Recurse -File -Filter transaction-journal.json).FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $tamperPackage = Get-Content -LiteralPath $tamperJournal.manifests.package.path -Raw -Encoding UTF8 | ConvertFrom-Json
            'external-tamper' | Add-Content -LiteralPath $tamperPackage.records[0].artifact_path -Encoding UTF8
            $tamperCount = @(Get-ChildItem -LiteralPath $tamper.Transactions -Directory -Force).Count
            $tamperRerun = Invoke-PrepareProcess -Case $tamper
            Assert-True ($tamperRerun.ExitCode -eq 6 -and $tamperRerun.Stderr -match 'UPGRADE_PREPARE_RECOVERY_REQUIRED') 'Tampered evidence did not block reentry.'
            Assert-True (@(Get-ChildItem -LiteralPath $tamper.Transactions -Directory -Force).Count -eq $tamperCount) 'Tampered reentry created another transaction.'
        }

        Invoke-SmokeCase 'multiple-transactions' {
            $multiple = New-PrepareCase 'multiple-transactions'
            $multiplePrepared = Invoke-PrepareProcess -Case $multiple
            Assert-True ($multiplePrepared.ExitCode -eq 0) 'Multiple setup prepare failed.'
            $originalTransaction = @(Get-ChildItem -LiteralPath $multiple.Transactions -Directory -Force)[0]
            Copy-Item -LiteralPath $originalTransaction.FullName -Destination (Join-Path $multiple.Transactions 'duplicate-prepared') -Recurse
            $multipleCount = @(Get-ChildItem -LiteralPath $multiple.Transactions -Directory -Force).Count
            $multipleRerun = Invoke-PrepareProcess -Case $multiple
            Assert-True ($multipleRerun.ExitCode -eq 6 -and $multipleRerun.Stderr -match 'UPGRADE_PREPARE_RECOVERY_REQUIRED') 'Multiple/corrupt prepared transactions did not block reentry.'
            Assert-True (@(Get-ChildItem -LiteralPath $multiple.Transactions -Directory -Force).Count -eq $multipleCount) 'Multiple reentry created another transaction.'
        }
    }

    Invoke-SmokeGroup 'formal-boundary' {
        $upgradeBatText = Get-Content -LiteralPath $UpgradeBat -Raw -Encoding UTF8
        Assert-True ($upgradeBatText -notmatch 'PrepareFormal|prepare') 'upgrade.bat publicly exposes PrepareFormal.'
        $formalAfter = @(Get-FormalBoundaryCanonical) -join "`n"
        Assert-True ($formalAfter -ceq $script:FormalBefore) 'Formal Windows/WSL targets or formal transaction root changed.'
    }

    Remove-TestTree $SuiteRoot
    if ($JunctionPath -and (Test-Path -LiteralPath $JunctionPath)) { Remove-Item -LiteralPath $JunctionPath -Force }
    Remove-TestTree $OutsideRoot
    Assert-True (-not (Test-Path -LiteralPath $SuiteRoot)) 'Suite TEMP residue remains.'
    Assert-True (-not (Test-Path -LiteralPath $OutsideRoot)) 'Outside TEMP residue remains.'
    Write-Output 'upgrade formal prepare smoke: PASS'
    exit 0
}catch {
    [Console]::Error.WriteLine("upgrade formal prepare smoke: FAIL: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))")
    try {
        if ($JunctionPath -and (Test-Path -LiteralPath $JunctionPath)) { Remove-Item -LiteralPath $JunctionPath -Force }
        if (Test-Path -LiteralPath $SuiteRoot) { Remove-TestTree $SuiteRoot }
        if (Test-Path -LiteralPath $OutsideRoot) { Remove-TestTree $OutsideRoot }
    }
    catch { [Console]::Error.WriteLine("cleanup failure: $($_.Exception.Message)") }
    exit 1
}
